import Foundation

/// dBFS level-meter math, ported verbatim from the Windows `Meter`. Peak is linear 0...1+.
enum Meter {
    static let floorDb: Float = -60

    static func db(_ peak: Float) -> Float {
        peak <= 0 ? -.infinity : 20 * log10(peak)
    }

    /// Bar fill 0...1 on the floorDb...0 dB scale.
    static func fraction(_ peak: Float) -> Float {
        let d = db(peak)
        if d.isInfinite { return 0 }
        return max(0, min(1, (d - floorDb) / (0 - floorDb)))
    }

    static func dbText(_ peak: Float) -> String {
        let d = db(peak)
        return d.isInfinite ? " -inf" : String(format: "%5.1f", d)
    }

    static func bar(_ peak: Float, width: Int) -> String {
        let filled = Int((fraction(peak) * Float(width)).rounded())
        return String(repeating: "█", count: filled) + String(repeating: "░", count: max(0, width - filled))
    }
}
