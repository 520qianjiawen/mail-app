import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

struct AtlasBackup: Codable, Sendable {
    static let format = "mail-lite.atlas-crm"
    static let version = 1
    static let limit = 64 * 1024 * 1024
    let format: String
    let version: Int
    let createdAt: Date
    var data: AtlasData

    init(data: AtlasData, createdAt: Date = Date()) {
        self.format = Self.format
        self.version = Self.version
        self.createdAt = createdAt
        self.data = data
    }

    static func read(_ url: URL) throws -> Self {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size > 0, size <= limit else { throw AtlasBackupError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while bytes.count <= limit {
            guard let part = try handle.read(upToCount: min(65_536, limit + 1 - bytes.count)), !part.isEmpty else { break }
            bytes.append(part)
        }
        guard bytes.count > 0, bytes.count <= limit,
              let result = try? JSONDecoder().decode(Self.self, from: bytes)
        else { throw AtlasBackupError.invalid }
        try result.validate()
        return result
    }

    func validate() throws {
        guard format == Self.format, version == Self.version,
              createdAt.timeIntervalSinceReferenceDate.isFinite else { throw AtlasBackupError.unsupported }
        do { _ = try data.configuration.validated() }
        catch { throw AtlasBackupError.invalid }
        let projects = Set(data.inquiries.map(\.id))
        guard projects.count == data.inquiries.count,
              data.inquiries.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(data.links.map(\.key)).count == data.links.count,
              Set(data.links.map { [$0.account, $0.stableID] }).count == data.links.count,
              data.links.allSatisfy({ projects.contains($0.inquiry) && !$0.key.isEmpty &&
                                      !$0.account.isEmpty && !$0.stableID.isEmpty }),
              Set(data.followups.map(\.id)).count == data.followups.count,
              data.followups.allSatisfy({ projects.contains($0.inquiry) }),
              Set(data.history.map(\.id)).count == data.history.count,
              data.history.allSatisfy({ projects.contains($0.inquiry) }),
              Set(data.quotes.map(\.id)).count == data.quotes.count,
              Set(data.quotes.map { "\($0.number)#\($0.version)" }).count == data.quotes.count,
              data.quotes.allSatisfy({ projects.contains($0.inquiry) && $0.version > 0 &&
                                       Set($0.lines.map(\.id)).count == $0.lines.count })
        else { throw AtlasBackupError.invalid }
    }

    func save(_ destination: URL) throws {
        try validate()
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= Self.limit else { throw AtlasBackupError.invalid }
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".atlas-backup-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw AtlasBackupError.write }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); _ = unlink(temporary.path) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        // A hard link publishes valid bytes atomically without replacing a
        // file if another process creates the destination in the meantime.
        guard link(temporary.path, destination.path) == 0 else {
            throw errno == EEXIST ? AtlasBackupError.exists : AtlasBackupError.write
        }
    }
}

enum AtlasBackupError: LocalizedError {
    case invalid, unsupported, exists, write
    var errorDescription: String? {
        switch self {
        case .invalid: return "备份无效、损坏或超过 64 MB，未改变现有资料。"
        case .unsupported: return "备份格式或版本不兼容，未改变现有资料。"
        case .exists: return "目标文件已存在。请选择新的文件名，原文件未覆盖。"
        case .write: return "未能安全写入备份。请选择支持本地文件写入的新位置。"
        }
    }
}
