import Foundation

// Preset schema, kept byte-compatible with the Windows tool (PascalCase JSON keys) so files
// interoperate. On macOS `DeviceId` holds the Core Audio device UID.

struct DeviceRef: Codable {
    let id: String
    let name: String
    enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
}

struct InputConfig: Codable {
    let kind: String
    let deviceId: String
    let deviceName: String
    let volume: Float
    let enabled: Bool
    /// 1-based hardware capture channels (macOS-only extension). Omitted for loopback inputs and
    /// for devices taken as-is; absent in files written by the Windows tool or by older builds.
    let channels: [Int]?
    enum CodingKeys: String, CodingKey {
        case kind = "Kind", deviceId = "DeviceId", deviceName = "DeviceName",
             volume = "Volume", enabled = "Enabled", channels = "Channels"
    }
}

struct MixerConfig: Codable {
    let version: Int
    let monitor: DeviceRef?
    let inputs: [InputConfig]
    enum CodingKeys: String, CodingKey { case version = "Version", monitor = "Monitor", inputs = "Inputs" }
}

/// Loads/saves presets as `presets/<name>.json`.
enum PresetStore {
    static let directory = "presets"

    @discardableResult
    static func save(_ name: String, _ config: MixerConfig) throws -> String {
        try validate(name)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        let path = "\(directory)/\(name).json"
        try data.write(to: URL(fileURLWithPath: path))
        return path
    }

    static func load(_ name: String) throws -> MixerConfig {
        try validate(name)
        let path = "\(directory)/\(name).json"
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(MixerConfig.self, from: data)
    }

    static func list() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return files.compactMap { $0.hasSuffix(".json") ? String($0.dropLast(5)) : nil }.sorted()
    }

    private static func validate(_ name: String) throws {
        guard !name.isEmpty, !name.contains("/"), !name.contains(":"), name != "..", name != "." else {
            throw SimpleError("invalid preset name '\(name)'")
        }
    }
}

/// Outcome of trying to load the auto-saved session file at startup.
enum SessionLoadStatus {
    case none                  // no session file (first run, or it was cleared)
    case ok(MixerConfig)       // a valid session, ready to apply
    case corrupt(String)       // file present but unreadable (bad JSON / IO error); detail attached
    case tooNew(Int)           // file from a newer schema version than this build understands
}

/// Persists and restores the "last session" — the live mixer state, auto-snapshotted on every
/// change and reloaded on next startup. Stored as a single `session.json` in the working
/// directory, deliberately outside `presets/` so it never shows up in the `presets` list.
/// Reuses `MixerConfig` for serialisation; writes are atomic so a crash mid-write can't truncate it.
enum SessionStore {
    static let path = "session.json"
    static let currentVersion = 1
    private static var url: URL { URL(fileURLWithPath: path) }
    private static var backupURL: URL { URL(fileURLWithPath: path + ".bak") }

    /// Atomically write the session (Foundation writes to a temp file then renames), so a crash
    /// mid-write leaves the previous `session.json` intact rather than truncated.
    static func save(_ config: MixerConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }

    /// Attempt to load the session file. Never throws — a bad file must not block startup.
    static func tryLoad() -> SessionLoadStatus {
        guard FileManager.default.fileExists(atPath: path) else { return .none }
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(MixerConfig.self, from: data)
            if config.version > currentVersion { return .tooNew(config.version) }
            return .ok(config)
        } catch {
            return .corrupt("\(error)")
        }
    }

    /// Delete the session file (used by the `forget` command). No-op if absent.
    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Move a corrupt session aside to `session.json.bak` so it is neither retried on the next
    /// launch nor silently overwritten, and remains available for inspection. Best effort.
    static func backupCorrupt() {
        try? FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.moveItem(at: url, to: backupURL)
    }
}
