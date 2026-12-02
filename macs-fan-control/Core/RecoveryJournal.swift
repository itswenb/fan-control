import Foundation

public final class RecoveryJournal: ControlJournal {
    private let url: URL
    private let model: String
    private struct Record: Codable { var version: Int; var model: String; var fans: [String] }

    public init(model: String, url: URL = URL(fileURLWithPath: HelperConstants.supportPath + "/recovery.json")) {
        self.model = model; self.url = url
    }

    public func load() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count <= 4_096 else { throw ControlError.invalidConfiguration }
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.version == 1, !record.model.isEmpty,
              record.fans.isEmpty || record.model == model,
              record.fans.count <= 16,
              record.fans.allSatisfy({ SMCFanControl.fanIndex($0) != nil }) else { throw ControlError.invalidConfiguration }
        return Set(record.fans)
    }

    public func save(_ fans: Set<String>) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(Record(version: 1, model: model, fans: fans.sorted()))
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
