import Foundation

/// Interactive REPL — the parity surface for the Windows tool's command grammar.
/// Owns the device catalog and the mixer engine; dispatches typed commands and drives
/// context-aware Tab completion, the modal live-meter view (`levels`) and presets
/// (`save`/`load`).
final class Repl {
    private let catalog = DeviceCatalog()
    private let engine = MixerEngine()
    private var out = StdoutStream()

    private let commands = [
        "devices", "refresh", "channels", "add-input", "inputs", "mute", "unmute", "remove-input",
        "vol", "monitor", "rec", "status", "levels", "complete", "save", "load", "presets",
        "forget", "open", "help", "quit", "exit",
    ]

    func run(restore: Bool = true) {
        printBanner()
        printHelp()

        // Restore the previous session BEFORE subscribing below, so the restore itself does not
        // re-save — keeping any temporarily-missing devices in the file for next time.
        if restore {
            restoreSession()
        } else {
            print("(--no-restore: skipping session restore)")
        }

        // Print the device list after restore so the '*' marks reflect any restored inputs.
        catalog.print(to: &out, addedInputUIDs: engine.inputDeviceUIDs)

        // From here on, auto-save the live state on every change (atomic write; failures non-fatal).
        engine.onChange = { [weak self] in
            guard let self else { return }
            do { try SessionStore.save(self.engine.exportConfig()) }
            catch { print("WARN: could not save session: \(error)") }
        }

        // Strong capture is safe: the editor is local to run(), so it never outlives self.
        let editor = LineEditor { tokens in self.completionCandidates(tokens) }
        while true {
            guard let line = editor.readLine(prompt: "> ") else { break }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if parts.isEmpty { continue }
            do {
                if try handle(parts, line: line) { break }
            } catch {
                print("ERROR: \(error)")
            }
        }
        print("shutting down...")
        engine.dispose()
    }

    /// Returns true to quit.
    private func handle(_ parts: [String], line: String) throws -> Bool {
        switch parts[0].lowercased() {
        case "devices":
            catalog.print(to: &out, addedInputUIDs: engine.inputDeviceUIDs)

        case "refresh":
            catalog.refresh()
            catalog.print(to: &out, addedInputUIDs: engine.inputDeviceUIDs)

        case "channels":
            try handleChannels(parts)

        case "add-input":
            try handleAddInput(parts)

        case "inputs":
            let list = engine.inputList
            if list.isEmpty { print("  (no inputs — use 'add-input')") }
            for s in list {
                let state = s.dead ? "DEAD" : (s.enabled ? "on" : "muted")
                print("  \(s.id)  [\(state)]  \(s.kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0))  vol \(Int(s.volume * 100))%  \(s.deviceName)\(channelSuffix(s.channels))")
            }

        case "mute":
            try require(parts.count == 2, "usage: mute <id>")
            try engine.enable(parts[1], false)
            print("  \(parts[1]) muted")

        case "unmute":
            try require(parts.count == 2, "usage: unmute <id>")
            try engine.enable(parts[1], true)
            print("  \(parts[1]) unmuted")

        case "remove-input":
            try require(parts.count == 2, "usage: remove-input <id>")
            try engine.removeInput(parts[1])
            print("  removed \(parts[1])")

        case "vol":
            try require(parts.count == 3, "usage: vol <id> <0-200>")
            guard let pct = Float(parts[2]) else { throw SimpleError("usage: vol <id> <0-200>") }
            try engine.setVolume(parts[1], pct / 100)
            print("  \(parts[1]) volume -> \(Int(pct))%")

        case "monitor":
            try handleMonitor(parts)

        case "rec":
            try handleRec(parts)

        case "status":
            printStatus()

        case "levels":
            LiveLevels.run(engine: engine)

        case "complete":
            handleComplete(line)

        case "save":
            try require(parts.count == 2, "usage: save <name>")
            let path = try PresetStore.save(parts[1], engine.exportConfig())
            print("  saved: \(path)")

        case "load":
            try require(parts.count == 2, "usage: load <name>")
            print("  loading preset '\(parts[1])'...")
            let warnings = try engine.applyConfig(PresetStore.load(parts[1]), catalog: catalog)
            for w in warnings { print("  \(w)") }
            print("  loaded \(engine.inputList.count) input(s)")

        case "presets":
            let names = PresetStore.list()
            print(names.isEmpty ? "  (no presets)" : "  " + names.joined(separator: "   "))

        case "forget":
            SessionStore.clear()
            print("  session cleared — next launch starts with an empty mix")

        case "open":
            try handleOpen()

        case "help":
            printHelp()

        case "quit", "exit":
            return true

        default:
            print("unknown command '\(parts[0])' (type 'help')")
        }
        return false
    }

    // MARK: - Command handlers

    private func handleAddInput(_ parts: [String]) throws {
        try require(parts.count >= 2, "usage: add-input loopback [Rn] | add-input mic Cn")
        switch parts[1].lowercased() {
        case "loopback":
            let uid: String, name: String
            if parts.count >= 3 {
                let r = try resolveRender(parts[2])
                uid = r.uid; name = r.name
            } else {
                uid = "system"; name = "System Audio (all output)"
            }
            let input = try engine.addInput(kind: .loopback, backend: ProcessTap(),
                                            deviceUID: uid, deviceName: name)
            print("  added \(input.id) (loopback) <- \(name)")

        case "mic":
            try require(parts.count == 3 || parts.count == 4, Self.micUsage)
            let c = try resolveCapture(parts[2])
            let channels = try parseChannelSpec(parts.count == 4 ? parts[3] : nil, device: c, token: parts[2])
            let input = try engine.addInput(kind: .capture,
                                            backend: MicInput(deviceID: c.id, channels: channels),
                                            deviceUID: c.uid, deviceName: c.name,
                                            channels: channels)
            print("  added \(input.id) (mic) <- \(c.name)\(channelSuffix(channels, of: c.inputChannels))")
            if channels != nil && parts.count == 3 {
                print("  (defaulted to the first 2 of \(c.inputChannels) input channels — " +
                      "'channels \(parts[2])' lists them, 'add-input mic \(parts[2]) <ch>' picks others)")
            }

        default:
            throw SimpleError("usage: add-input loopback [Rn] | \(Self.micUsage)")
        }
    }

    private static let micUsage =
        "usage: add-input mic Cn [channels]   (channels: 1-2 | 3 | 1,3-4 | all)"

    /// List a capture device's per-channel names — the way to find out which pair is the mic and
    /// which is an interface's loopback/ADAT return before picking channels.
    private func handleChannels(_ parts: [String]) throws {
        try require(parts.count == 2, "usage: channels Cn")
        let c = try resolveCapture(parts[1])
        print("  \(c.name) — \(c.inputChannels) input channel(s):")
        for (i, name) in inputChannelNames(c.id, count: c.inputChannels).enumerated() {
            print(String(format: "    %2d  %@", i + 1, name))
        }
    }

    /// Parse a channel spec: "1-2" (range), "1,3-4" (list), "3" (single) or "all" (no selection).
    /// A nil/empty spec falls back to `MicInput.defaultChannels`.
    private func parseChannelSpec(_ spec: String?, device: AudioDevice, token: String) throws -> [Int]? {
        guard let spec, !spec.isEmpty else {
            return MicInput.defaultChannels(inputChannels: device.inputChannels)
        }
        if spec.lowercased() == "all" { return nil }

        var channels: [Int] = []
        for piece in spec.split(separator: ",") {
            let bounds = piece.split(separator: "-", maxSplits: 1).map(String.init)
            guard let low = Int(bounds[0]), low >= 1 else { throw SimpleError(Self.micUsage) }
            if bounds.count == 2 {
                guard let high = Int(bounds[1]), high >= low else { throw SimpleError(Self.micUsage) }
                channels.append(contentsOf: low...high)
            } else {
                channels.append(low)
            }
        }
        guard !channels.isEmpty else { throw SimpleError(Self.micUsage) }
        if let bad = channels.first(where: { $0 > device.inputChannels }) {
            throw SimpleError("channel \(bad) out of range — '\(device.name)' has " +
                              "\(device.inputChannels) input channel(s) (try 'channels \(token)')")
        }
        return channels
    }

    private func channelSuffix(_ channels: [Int]?, of total: Int? = nil) -> String {
        guard let channels, !channels.isEmpty else { return "" }
        let of = total.map { " of \($0)" } ?? ""
        return "  [ch \(InputSource.describeChannels(channels))\(of)]"
    }

    private func handleMonitor(_ parts: [String]) throws {
        try require(parts.count == 2, "usage: monitor Rn | monitor off")
        if parts[1].lowercased() == "off" {
            engine.monitorOff()
            print("  monitor off")
            return
        }
        let r = try resolveRender(parts[1])
        try engine.setMonitor(deviceID: r.id, uid: r.uid, name: r.name)
        print("  monitoring -> \(r.name)")
    }

    private func handleRec(_ parts: [String]) throws {
        try require(parts.count >= 2, "usage: rec start [name] | rec stop")
        switch parts[1].lowercased() {
        case "start":
            // Match the Windows tool: take a file *name* (strip any directory components),
            // ensure a .m4a extension, and always place it under recordings/.
            let fileName: String
            if parts.count >= 3 {
                var name = (parts[2] as NSString).lastPathComponent
                if !name.lowercased().hasSuffix(".m4a") { name += ".m4a" }
                fileName = name
            } else {
                fileName = "mix_\(timestamp()).m4a"
            }
            try engine.recStart(path: "recordings/\(fileName)")
            print("  recording -> \(engine.recordingPath)")
        case "stop":
            print("  saved: \(engine.recStop())")
        default:
            throw SimpleError("usage: rec start [name] | rec stop")
        }
    }

    private func handleComplete(_ line: String) {
        var rest = String(line.dropFirst(min("complete".count, line.count)))
        if rest.hasPrefix(" ") { rest.removeFirst() }   // keep a trailing space (fresh slot)
        let tokens = LineEditor.tokenize(rest)
        let matches = LineEditor.match(completionCandidates(tokens), prefix: tokens.last ?? "")
        print(matches.isEmpty ? "  (no candidates)" : "  " + matches.joined(separator: "   "))
    }

    /// Open the recordings/ folder in Finder (the macOS analogue of the Windows `explorer`).
    /// vmixer links no AppKit, so shell out to `/usr/bin/open` rather than use NSWorkspace.
    private func handleOpen() throws {
        let dir = "recordings"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let abs = URL(fileURLWithPath: dir).standardizedFileURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [abs]
        try p.run()
        print("  opening \(abs)")
    }

    // MARK: - Status / levels

    private func printStatus() {
        print("  mix format: 48000 Hz / stereo / float32")
        print("  monitor:    \(engine.monitorName ?? "off")")
        if engine.isRecording {
            let secs = Double(engine.recordedFrames) / 48000
            print("  recording:  ON -> \(engine.recordingPath)  (\(hms(secs)), \(engine.recordedFrames) frames)")
        } else {
            print("  recording:  off")
        }
        print("  inputs:     \(engine.inputList.count)")
        for s in engine.inputList {
            let state = (s.dead ? "DEAD" : (s.enabled ? "on" : "muted")).padding(toLength: 5, withPad: " ", startingAt: 0)
            print("    \(s.id)  [\(state)]  \(s.kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0))  vol \(Int(s.volume * 100))%  \(s.deviceName)\(channelSuffix(s.channels))")
        }
    }

    /// Format a duration in seconds as hh:mm:ss (matches the Windows status line).
    private func hms(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }

    // MARK: - Device token resolution (R0 / C0 / bare number)

    private func resolveRender(_ token: String) throws -> AudioDevice {
        guard let i = parseIndex(token, prefix: "R"), let d = catalog.render(i) else {
            throw SimpleError("no render device '\(token)' (try 'devices')")
        }
        return d
    }

    private func resolveCapture(_ token: String) throws -> AudioDevice {
        guard let i = parseIndex(token, prefix: "C"), let d = catalog.capture(i) else {
            throw SimpleError("no capture device '\(token)' (try 'devices')")
        }
        return d
    }

    private func parseIndex(_ token: String, prefix: Character) -> Int? {
        let t = token.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, t.first!.uppercased() == String(prefix), let i = Int(t.dropFirst()) { return i }
        return Int(t)   // accept a bare number too
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw SimpleError(message) }
    }

    // MARK: - Completion grammar (mirrors the Windows CompletionCandidates)

    private func completionCandidates(_ tokens: [String]) -> [String] {
        let slot = tokens.count - 1
        if slot <= 0 { return commands }
        switch tokens[0].lowercased() {
        case "add-input":
            if slot == 1 { return ["loopback", "mic"] }
            if slot == 2 {
                switch tokens[1].lowercased() {
                case "loopback": return renderTokens()
                case "mic": return captureTokens()
                default: return []
                }
            }
            if slot == 3, tokens[1].lowercased() == "mic" { return channelSpecTokens(tokens[2]) }
            return []
        case "channels":
            return slot == 1 ? captureTokens() : []
        case "mute", "unmute", "remove-input":
            return slot == 1 ? inputIds() : []
        case "vol":
            return slot == 1 ? inputIds() : []
        case "monitor":
            return slot == 1 ? renderTokens() + ["off"] : []
        case "rec":
            return slot == 1 ? ["start", "stop"] : []
        case "save", "load":
            return slot == 1 ? PresetStore.list() : []
        default:
            return []
        }
    }

    /// Channel-spec suggestions for `add-input mic Cn <here>`: consecutive pairs of the device's
    /// inputs, plus "all". Falls back to just "all" when the device token doesn't resolve.
    private func channelSpecTokens(_ deviceToken: String) -> [String] {
        guard let device = try? resolveCapture(deviceToken), device.inputChannels > 2 else { return ["all"] }
        var tokens: [String] = []
        var channel = 1
        while channel + 1 <= device.inputChannels {
            tokens.append("\(channel)-\(channel + 1)")
            channel += 2
        }
        return tokens + ["all"]
    }

    private func renderTokens() -> [String] { (0..<catalog.renderDevices.count).map { "R\($0)" } }
    private func captureTokens() -> [String] { (0..<catalog.captureDevices.count).map { "C\($0)" } }
    private func inputIds() -> [String] { engine.inputList.map(\.id) }

    // MARK: - Session restore

    /// Restore the auto-saved session at startup. Never crashes: a missing/corrupt/newer file
    /// degrades to an empty mix with a clear message. Reuses `engine.applyConfig`, which already
    /// skips unavailable devices gracefully (returns them as warnings).
    private func restoreSession() {
        switch SessionStore.tryLoad() {
        case .none:
            return   // first run / cleared — start with an empty mix, nothing to report

        case .corrupt(let detail):
            SessionStore.backupCorrupt()
            print("WARN: previous session is unreadable (\(detail)) — ignored, " +
                  "moved to \(SessionStore.path).bak. Starting with an empty mix.")

        case .tooNew(let v):
            print("WARN: session file is from a newer version (v\(v)) — not loaded to avoid " +
                  "misconfiguration (file kept). Starting with an empty mix.")

        case .ok(let config):
            let total = config.inputs.count
            print("Restoring previous session (\(total) input\(total == 1 ? "" : "s"))...")
            do {
                let warnings = try engine.applyConfig(config, catalog: catalog)
                for w in warnings { print("  \(w)") }
                let restored = engine.inputList.count
                if restored < total {
                    print("  \(restored)/\(total) inputs restored (\(total - restored) skipped — " +
                          "device(s) not connected; kept in session for next time)")
                }
            } catch {
                print("WARN: could not fully restore session: \(error). Starting with what loaded.")
            }
        }
    }

    // MARK: - Banner / help

    private func printBanner() {
        print("""

        === vmixer — macOS virtual audio mixer (record / monitor) ===
        Mix system audio (Core Audio tap) + mic(s), balance volumes live, record to M4A.
        Type 'help' for commands.  Requires macOS 14.4+ and audio/mic permission.
        """)
    }

    private func printHelp() {
        print("""
        Commands:
          devices                       list render (R0..) and capture (C0..) devices
          refresh                       re-enumerate devices
          channels Cn                   list a capture device's input channel names
          add-input loopback [Rn]       add a system-audio (loopback) input
          add-input mic Cn [channels]   add a mic / line input, optionally picking channels
                                        (1-2 | 3 | 1,3-4 | all; default: first 2 channels)
          inputs                        list current mixer inputs
          mute <id>                     drop an input out of the mix (keeps it; un-mute is instant)
          unmute <id>                   route a muted input back into the mix
          remove-input <id>             remove an input entirely (closes its capture device)
          vol <id> <0-200>              set input volume (100 = unity, 200 = +6 dB)
          monitor Rn | monitor off      play the mix out to render device Rn
          rec start [name] | rec stop   record the mix to recordings/<name>.m4a (AAC)
          status                        show engine status, recording time and inputs
          levels                        live per-input dBFS meters (Esc/Enter/q to return)
          complete <text>               show Tab-completion candidates for a partial command
          save <name>                   save current inputs + monitor as a preset
          load <name>                   load a preset (replaces the current setup)
          presets                       list saved presets
          forget                        clear the auto-saved session (next launch starts empty)
          open                          open the recordings/ folder in Finder
          help                          this help
          quit | exit                   shut down cleanly

        Press <Tab> to auto-complete commands, sub-commands, device ids (R0/C0..) and input ids.
        The mixer auto-saves your setup and restores it on next launch ('forget' to clear,
        run with --no-restore to skip restoring once).
        """)
    }
}
