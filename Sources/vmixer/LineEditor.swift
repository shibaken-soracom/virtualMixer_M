import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// Minimal interactive line reader with context-aware Tab completion, ported from the Windows
/// `LineEditor`. Uses termios raw mode + ANSI escapes. When stdin is not a TTY (piped /
/// scripted), it transparently falls back to `Swift.readLine()` so automation keeps working.
///
/// Editing is byte-oriented and fully correct for ASCII (all commands, device ids, input ids,
/// preset names). Pasted multi-byte UTF-8 still round-trips into the final string.
final class LineEditor {
    /// Given the current tokens (last element = token being completed), return candidates.
    private let completer: ([String]) -> [String]
    private let isTTY: Bool

    init(completer: @escaping ([String]) -> [String]) {
        self.completer = completer
        self.isTTY = isatty(STDIN_FILENO) != 0
    }

    /// Write to stdout via the stdio path (matches `print`), flushing immediately.
    private func emit(_ string: String) {
        Swift.print(string, terminator: "")
        fflush(stdout)
    }

    /// Read one line. Returns nil on EOF (Ctrl-D / closed pipe).
    func readLine(prompt: String) -> String? {
        guard isTTY else {
            emit(prompt)
            return Swift.readLine(strippingNewline: true)
        }
        return readLineRaw(prompt: prompt)
    }

    // MARK: - Raw-mode editor

    private func readLineRaw(prompt: String) -> String? {
        var original = termios()
        tcgetattr(STDIN_FILENO, &original)
        var raw = original
        // Disable canonical mode + echo; keep ISIG so Ctrl-C/Ctrl-Z behave normally.
        raw.c_lflag &= ~UInt(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        defer { tcsetattr(STDIN_FILENO, TCSANOW, &original) }

        var bytes: [UInt8] = []
        var cursor = 0
        render(prompt: prompt, bytes: bytes, cursor: cursor)

        while true {
            var byte: UInt8 = 0
            let n = read(STDIN_FILENO, &byte, 1)
            if n <= 0 { return bytes.isEmpty ? nil : decoded(bytes) }   // EOF

            switch byte {
            case 0x0A, 0x0D:                                  // Enter
                emit("\r\n")
                return decoded(bytes)

            case 0x7F, 0x08:                                  // Backspace / Delete-left
                if cursor > 0 { bytes.remove(at: cursor - 1); cursor -= 1 }
                render(prompt: prompt, bytes: bytes, cursor: cursor)

            case 0x09:                                        // Tab
                complete(prompt: prompt, bytes: &bytes, cursor: &cursor)

            case 0x1B:                                        // ESC sequence (arrows/home/end/del)
                handleEscape(bytes: &bytes, cursor: &cursor)
                render(prompt: prompt, bytes: bytes, cursor: cursor)

            case 0x20...0x7E:                                 // printable ASCII
                bytes.insert(byte, at: cursor); cursor += 1
                render(prompt: prompt, bytes: bytes, cursor: cursor)

            case 0x80...0xFF:                                 // UTF-8 continuation/lead (pasted)
                bytes.insert(byte, at: cursor); cursor += 1
                render(prompt: prompt, bytes: bytes, cursor: cursor)

            default:
                break
            }
        }
    }

    private func handleEscape(bytes: inout [UInt8], cursor: inout Int) {
        var b1: UInt8 = 0, b2: UInt8 = 0
        guard read(STDIN_FILENO, &b1, 1) == 1, b1 == UInt8(ascii: "["),
              read(STDIN_FILENO, &b2, 1) == 1 else { return }
        switch b2 {
        case UInt8(ascii: "C"): if cursor < bytes.count { cursor += 1 }   // →
        case UInt8(ascii: "D"): if cursor > 0 { cursor -= 1 }             // ←
        case UInt8(ascii: "H"): cursor = 0                                // Home
        case UInt8(ascii: "F"): cursor = bytes.count                      // End
        case UInt8(ascii: "3"):                                           // Delete (ESC[3~)
            var tilde: UInt8 = 0
            _ = read(STDIN_FILENO, &tilde, 1)
            if cursor < bytes.count { bytes.remove(at: cursor) }
        default: break
        }
    }

    private func render(prompt: String, bytes: [UInt8], cursor: Int) {
        var out = "\r" + prompt + decoded(bytes) + "\u{1B}[K"
        let tail = bytes.count - cursor
        if tail > 0 { out += "\u{1B}[\(tail)D" }
        emit(out)
    }

    private func decoded(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    // MARK: - Completion

    private func complete(prompt: String, bytes: inout [UInt8], cursor: inout Int) {
        let line = decoded(bytes)
        let tokens = Self.tokenize(line)
        let candidates = Self.match(completer(tokens), prefix: tokens.last ?? "")
        guard !candidates.isEmpty else { return }

        if candidates.count == 1 {
            replaceTail(&bytes, &cursor, with: candidates[0] + " ")
        } else {
            let lcp = Self.longestCommonPrefix(candidates)
            if lcp.count > (tokens.last?.count ?? 0) {
                replaceTail(&bytes, &cursor, with: lcp)
            }
            emit("\r\n  " + candidates.joined(separator: "   ") + "\r\n")
        }
        render(prompt: prompt, bytes: bytes, cursor: cursor)
    }

    /// Replace the trailing token with `replacement` (cursor moves to end).
    private func replaceTail(_ bytes: inout [UInt8], _ cursor: inout Int, with replacement: String) {
        let line = decoded(bytes)
        let head = Self.replaceTail(line, with: replacement)
        bytes = Array(head.utf8)
        cursor = bytes.count
    }

    // MARK: - Pure string helpers (testable; ported from Windows LineEditor)

    /// Split on spaces. A trailing space opens a fresh (empty) token slot.
    static func tokenize(_ line: String) -> [String] {
        var tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if line.isEmpty || line.hasSuffix(" ") { tokens.append("") }
        return tokens
    }

    /// Case-insensitive prefix filter.
    static func match(_ candidates: [String], prefix: String) -> [String] {
        guard !prefix.isEmpty else { return candidates }
        let lower = prefix.lowercased()
        return candidates.filter { $0.lowercased().hasPrefix(lower) }
    }

    static func longestCommonPrefix(_ values: [String]) -> String {
        guard var prefix = values.first else { return "" }
        for v in values.dropFirst() {
            while !v.lowercased().hasPrefix(prefix.lowercased()) {
                prefix = String(prefix.dropLast())
                if prefix.isEmpty { return "" }
            }
        }
        return prefix
    }

    /// Replace the last whitespace-delimited token of `line` with `replacement`.
    static func replaceTail(_ line: String, with replacement: String) -> String {
        if let idx = line.lastIndex(of: " ") {
            return String(line[...idx]) + replacement
        }
        return replacement
    }
}
