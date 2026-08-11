import AVFoundation
import CoreAudio
import CMixerSupport
import Foundation

/// The mixer: owns the `AVAudioEngine` graph, the inputs, monitor selection, and recording.
///
/// Graph:  sources → mixNode → mainMixerNode → outputNode(device)
///                    └ record tap ┘   └ monitor volume ┘
/// The record tap sits on `mixNode` (before the monitor-volume stage on `mainMixerNode`), so
/// "monitor off" silences the speakers without silencing the recording. Each input is an
/// `InputSource` whose `AVAudioSourceNode` pulls from its capture ring on the engine's clock,
/// which removes the Windows "pull pump" for the common (monitored) case.
final class MixerEngine {
    /// Internal mix bus format: 48 kHz stereo float32 — recordings are always this.
    static let mixFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!

    private let engine = AVAudioEngine()
    private let mixNode = AVAudioMixerNode()
    private var inputs: [InputSource] = []
    private var nextInputNumber = 0

    private(set) var monitorUID: String?
    private(set) var monitorName: String?

    // Recording: tap on mixNode → record ring → writer thread → Recorder (off the RT thread).
    private let recorder = Recorder()
    private let recordBitRate: UInt32
    private var recordRing: RingBuffer?
    private var recordScratch: UnsafeMutablePointer<Float>?
    private var recordWriter: Thread?
    private var recordDone: DispatchSemaphore?

    init(bitRate: UInt32 = 192_000) {
        recordBitRate = bitRate
        engine.attach(mixNode)
        engine.connect(mixNode, to: engine.mainMixerNode, format: Self.mixFormat)
        // Touching mainMixerNode connects it to outputNode (default output device).
        // Start with the audible monitor OFF: monitoring is opt-in via `monitor Rn`.
        // Otherwise the engine would replay the captured system audio over the original
        // output the moment an input is added — heard as an echo. (`outputVolume` defaults
        // to 1.0, which also made `status` report "off" while audio was actually playing.)
        engine.mainMixerNode.outputVolume = 0
    }

    var inputList: [InputSource] { inputs }

    /// UIDs of all added inputs - used to mark them in the device list.
    var inputDeviceUIDs: Set<String> { Set(inputs.map { $0.deviceUID }) }
    var isRecording: Bool { recorder.isRecording }
    var recordingPath: String { recorder.outputPath }
    var recordedFrames: Int { recorder.framesWritten }

    /// Called after any change that affects `exportConfig()` (inputs added/removed, volume, mute
    /// state, monitor selection). The host sets this to auto-persist the session. Suppressed during
    /// `applyConfig` (which fires once at the end instead) and during `dispose` (so teardown never
    /// persists an emptied state).
    var onChange: (() -> Void)?
    private var suspendChange = false
    private func raiseChange() { if !suspendChange { onChange?() } }

    func input(_ id: String) -> InputSource? { inputs.first { $0.id == id } }

    // MARK: - Engine lifecycle

    private func ensureRunning() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    // MARK: - Inputs

    @discardableResult
    func addInput(kind: SourceKind, backend: CaptureBackend,
                  deviceUID: String, deviceName: String,
                  channels: [Int]? = nil) throws -> InputSource {
        let format = try backend.start()
        let id = "i\(nextInputNumber)"
        nextInputNumber += 1
        let input = InputSource(id: id, kind: kind, deviceUID: deviceUID,
                                deviceName: deviceName, backend: backend, format: format,
                                channels: channels)
        engine.attach(input.sourceNode)
        engine.connect(input.sourceNode, to: mixNode,
                       format: input.sourceNode.outputFormat(forBus: 0))
        inputs.append(input)
        try ensureRunning()
        raiseChange()
        return input
    }

    func setVolume(_ id: String, _ volume: Float) throws {
        guard let input = input(id) else { throw SimpleError("no input '\(id)'") }
        input.setVolume(volume)
        raiseChange()
    }

    func enable(_ id: String, _ on: Bool) throws {
        guard let input = input(id) else { throw SimpleError("no input '\(id)'") }
        input.setEnabled(on)
        raiseChange()
    }

    func removeInput(_ id: String) throws {
        guard let idx = inputs.firstIndex(where: { $0.id == id }) else {
            throw SimpleError("no input '\(id)'")
        }
        let input = inputs.remove(at: idx)
        engine.detach(input.sourceNode)
        input.teardown()
        raiseChange()
    }

    func clearInputs() {
        for input in inputs {
            engine.detach(input.sourceNode)
            input.teardown()
        }
        inputs.removeAll()
        nextInputNumber = 0
        raiseChange() // suppressed when called from applyConfig; covers any future direct callers
    }

    // MARK: - Monitor

    /// Route the mix to `deviceID` (audible). Pauses/restarts the engine to rebind the device.
    func setMonitor(deviceID: AudioObjectID, uid: String, name: String) throws {
        let wasRunning = engine.isRunning
        if wasRunning { engine.stop() }
        guard let outUnit = engine.outputNode.audioUnit else {
            throw SimpleError("output node has no audio unit")
        }
        var dev = deviceID
        try checkCA(AudioUnitSetProperty(outUnit, kAudioOutputUnitProperty_CurrentDevice,
                                         kAudioUnitScope_Global, 0, &dev,
                                         UInt32(MemoryLayout<AudioDeviceID>.size)),
                    "set monitor device")
        engine.mainMixerNode.outputVolume = 1
        monitorUID = uid
        monitorName = name
        try ensureRunning()
        raiseChange()
    }

    /// Mute the audible monitor while keeping the engine clocked (recording continues).
    func monitorOff() {
        engine.mainMixerNode.outputVolume = 0
        monitorUID = nil
        monitorName = nil
        raiseChange()
    }

    // MARK: - Recording

    func recStart(path: String) throws {
        guard !recorder.isRecording else { throw SimpleError("already recording") }
        let channels = Int(Self.mixFormat.channelCount)
        let rate = Self.mixFormat.sampleRate
        try recorder.start(path: path, sampleRate: rate, channels: channels, bitRate: recordBitRate)

        let ring = RingBuffer(minFloats: Int(rate) * channels)        // ~1 s of slack
        recordRing = ring
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 16384 * channels)
        recordScratch = scratch
        let ringPtr = ring.raw

        // Tap the post-mix, pre-monitor-volume signal; interleave into the record ring.
        mixNode.installTap(onBus: 0, bufferSize: 4096, format: Self.mixFormat) { buffer, _ in
            guard let chData = buffer.floatChannelData else { return }
            let frames = min(Int(buffer.frameLength), 16384)
            let ch = Int(buffer.format.channelCount)
            var f = 0
            while f < frames {
                var c = 0
                while c < ch { scratch[f * ch + c] = chData[c][f]; c += 1 }
                f += 1
            }
            _ = vm_ring_write(ringPtr, scratch, UInt32(frames * ch))
        }

        startRecordWriter(channels: channels)
        try ensureRunning()
    }

    @discardableResult
    func recStop() -> String {
        mixNode.removeTap(onBus: 0)
        if let writer = recordWriter {
            writer.cancel()
            recordDone?.wait()
            recordWriter = nil
            recordDone = nil
        }
        let path = recorder.stop()
        recordScratch?.deallocate()
        recordScratch = nil
        recordRing = nil
        return path
    }

    private func startRecordWriter(channels: Int) {
        guard let ring = recordRing else { return }
        let blockFloats = 8192 * channels
        let done = DispatchSemaphore(value: 0)
        recordDone = done
        let ringPtr = ring.raw
        let rec = recorder
        let writer = Thread {
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: blockFloats)
            defer { buf.deallocate() }
            while true {
                let got = Int(vm_ring_read(ringPtr, buf, UInt32(blockFloats)))
                if got > 0 {
                    try? rec.write(buf, frames: got / channels)
                } else if Thread.current.isCancelled {
                    break
                } else {
                    usleep(3000)
                }
            }
            done.signal()
        }
        recordWriter = writer
        writer.start()
    }

    // MARK: - Presets

    func exportConfig() -> MixerConfig {
        let monitor = monitorUID.map { DeviceRef(id: $0, name: monitorName ?? "") }
        let configs = inputs.map {
            InputConfig(kind: $0.kind.rawValue, deviceId: $0.deviceUID,
                        deviceName: $0.deviceName, volume: $0.volume, enabled: $0.enabled,
                        channels: $0.channels)
        }
        return MixerConfig(version: SessionStore.currentVersion, monitor: monitor, inputs: configs)
    }

    /// Replace the current setup from a preset. Returns human-readable warnings (skipped inputs).
    @discardableResult
    func applyConfig(_ config: MixerConfig, catalog: DeviceCatalog) throws -> [String] {
        // Suppress per-step change events while rebuilding; persist once at the end so a manual
        // 'load' saves the result, but the startup restore (run before the host subscribes) does not.
        suspendChange = true
        var warnings: [String] = []
        do {
            monitorOff()
            clearInputs()

            for ic in config.inputs {
                let kind = SourceKind(rawValue: ic.kind) ?? .capture
                switch kind {
                case .loopback:
                    // System taps are global; recreate one and keep the stored display name/uid.
                    let input = try addInput(kind: .loopback, backend: ProcessTap(),
                                             deviceUID: ic.deviceId, deviceName: ic.deviceName)
                    input.setVolume(ic.volume)
                    input.setEnabled(ic.enabled)
                case .capture:
                    guard let dev = catalog.findCapture(uid: ic.deviceId, name: ic.deviceName) else {
                        warnings.append("skipped mic '\(ic.deviceName)' (device not found)")
                        continue
                    }
                    // Presets written before channel selection existed carry no channel list; give
                    // them today's default rather than the old capture-everything behaviour, which
                    // is what folded an interface's loopback channels into the mic.
                    let channels = ic.channels ?? MicInput.defaultChannels(inputChannels: dev.inputChannels)
                    let input = try addInput(kind: .capture,
                                             backend: MicInput(deviceID: dev.id, channels: channels),
                                             deviceUID: dev.uid, deviceName: dev.name,
                                             channels: channels)
                    input.setVolume(ic.volume)
                    input.setEnabled(ic.enabled)
                }
            }

            if let m = config.monitor {
                if let dev = catalog.findRender(uid: m.id, name: m.name) {
                    try setMonitor(deviceID: dev.id, uid: dev.uid, name: dev.name)
                } else {
                    warnings.append("skipped monitor '\(m.name)' (device not found)")
                }
            }
        } catch {
            suspendChange = false
            throw error
        }
        suspendChange = false
        raiseChange() // persist the applied config once (no-op at startup, before the host subscribes)
        return warnings
    }

    // MARK: - Teardown

    func dispose() {
        // Teardown must never persist: suppress change events so the emptying below cannot
        // overwrite the saved session with a blank state.
        suspendChange = true
        if recorder.isRecording { _ = recStop() }
        engine.stop()
        clearInputs()
    }

    deinit { dispose() }
}

/// A simple user-facing error with a message (for REPL command validation).
struct SimpleError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}
