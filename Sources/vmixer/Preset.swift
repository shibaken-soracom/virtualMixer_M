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
    enum CodingKeys: String, CodingKey {
        case kind = "Kind", deviceId = "DeviceId", deviceName = "DeviceName",
             volume = "Volume", enabled = "Enabled"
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
