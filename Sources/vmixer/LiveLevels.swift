import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The modal live-meter view for the `levels` command: repaints one colored bar per input
/// in place (~10 Hz) until Esc / Enter / q. Falls back to a one-shot snapshot when stdin is
/// redirected (scripted). Ported from the Windows `LiveLevels`.
///
/// The engine free-runs once started, so each input's `lastPeak` updates continuously without
/// any separate meter pump.
enum LiveLevels {
    private static let barWidth = 28

    // ANSI SGR colors
    private static let green = "\u{1B}[32m"
    private static let yellow = "\u{1B}[33m"
    private static let red = "\u{1B}[31m"
    private static let gray = "\u{1B}[90m"
    private static let reset = "\u{1B}[0m"

    static func run(engine: MixerEngine) {
        guard isatty(STDIN_FILENO) != 0 else { snapshot(engine: engine); return }

        let inputs = engine.inputList
        let rows = max(1, inputs.count)

        var original = termios()
        tcgetattr(STDIN_FILENO, &original)
        var raw = original
        raw.c_lflag &= ~UInt(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)

        emit("\u{1B}[?25l")   // hide cursor
        emit("Live levels (dBFS) — green ok / yellow hot / red clip — Esc/Enter/q to exit\r\n")
        for _ in 0..<rows { emit("\r\n") }   // reserve the block

        defer {
            emit("\u{1B}[?25h")               // show cursor
            tcsetattr(STDIN_FILENO, TCSANOW, &original)
            emit("\r\n")
        }

        while true {
            emit("\u{1B}[\(rows)A")           // cursor up to top of block
            let list = engine.inputList
            for i in 0..<rows {
                if i < list.count {
                    emit("\r" + meterRow(list[i]) + "\u{1B}[K\r\n")
                } else {
                    emit("\r\u{1B}[K\r\n")
                }
            }
            // Wait up to ~100 ms for a key; the timeout doubles as the refresh interval.
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) > 0 {
                var byte: UInt8 = 0
                if read(STDIN_FILENO, &byte, 1) == 1 {
                    if byte == 0x1B || byte == 0x0A || byte == 0x0D
                        || byte == UInt8(ascii: "q") || byte == UInt8(ascii: "Q") {
                        break
                    }
                }
            }
        }
    }

    static func snapshot(engine: MixerEngine) {
        let list = engine.inputList
        if list.isEmpty { print("  (no inputs — add one with 'add-input')"); return }
        for s in list { print("  " + plainRow(s)) }
    }

    // MARK: - Row rendering

    private static func meterRow(_ s: InputSource) -> String {
        let peak = max(0, min(1, s.lastPeak))
        let filled = Int((Meter.fraction(peak) * Float(barWidth)).rounded())
        var bar = ""
        for i in 0..<barWidth {
            if i < filled {
                let cellFrac = Double(i + 1) / Double(barWidth)
                let color = cellFrac <= 0.6 ? green : (cellFrac <= 0.85 ? yellow : red)
                bar += color + "█"
            } else {
                bar += gray + "░"
            }
        }
        bar += reset
        let label = (s.enabled ? s.id : "\(s.id)!").padding(toLength: 4, withPad: " ", startingAt: 0)
        return "  \(label) \(bar)  \(Meter.dbText(peak)) dB  \(s.deviceName)"
    }

    private static func plainRow(_ s: InputSource) -> String {
        let peak = max(0, min(1, s.lastPeak))
        let label = (s.enabled ? s.id : "\(s.id)!").padding(toLength: 4, withPad: " ", startingAt: 0)
        return "\(label) \(Meter.bar(peak, width: barWidth))  \(Meter.dbText(peak)) dB  \(s.deviceName)"
    }

    private static func emit(_ string: String) {
        print(string, terminator: "")
        fflush(stdout)
    }
}
