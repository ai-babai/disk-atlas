import Darwin
import Foundation

public enum FileKind: String, Codable, CaseIterable, Sendable {
    case folder, video, audio, image, document, archive, code, other, link

    public var title: String {
        switch self {
        case .folder: return L10n.text("Папки")
        case .video: return L10n.text("Видео")
        case .audio: return L10n.text("Аудио")
        case .image: return L10n.text("Изображения")
        case .document: return L10n.text("Документы")
        case .archive: return L10n.text("Архивы")
        case .code: return L10n.text("Код и данные")
        case .other: return L10n.text("Остальное")
        case .link: return L10n.text("Ссылки")
        }
    }

    public static func classify(_ url: URL) -> FileKind { FileFormat.kind(url) }
}

public struct Entry: Codable, Identifiable, Sendable {
    public var id: Int
    public var parent: Int?
    public var name: String
    public var path: String
    public var kind: FileKind
    public var bytes: Int64
    public var logicalBytes: Int64
    public var fileCount: Int
    public var modified: Date
    public var created: Date? = nil
    public var sharedLink: Bool
    public var children: [Int]
    public var cloudOnly: Bool? = nil
    public var isDirectory: Bool { kind == .folder }
    // Running estimate of the uncompressed snapshot, not RAM or source-file size.
    public var estimatedMetadataBytes: Int64 { Int64(220 + name.utf8.count + path.utf8.count) }
}

public struct ScanIssue: Codable, Sendable {
    public var path: String
    public var message: String
}

public struct ScanProgress: Sendable {
    public var entries: Int
    public var bytes: Int64
    public var currentPath: String
    public var metadataBytes: Int64 = 0
}

public struct Snapshot: Codable, Sendable {
    public var version: Int = 1
    public var root: String
    public var roots: [String]?
    public var created: Date
    public var elapsed: Double
    public var volumeTotal: Int64
    public var volumeFree: Int64
    public var entries: [Entry]
    public var issues: [ScanIssue]
    public var issueCount: Int
    public var cancelled: Bool
    public var excludesSharedAPFSBlocks: Bool? = nil
    public var rootEntry: Entry { entries[0] }
    public var scanRoots: [String] { roots ?? [root] }
    public var isComposite: Bool { scanRoots.count > 1 }

    public func children(of id: Int, logical: Bool = false) -> [Entry] {
        entries[id].children.map { entries[$0] }.sorted {
            let a = logical ? $0.logicalBytes : $0.bytes
            let b = logical ? $1.logicalBytes : $1.bytes
            return a == b ? $0.path < $1.path : a > b
        }
    }

    public func descendants(of id: Int) -> [Entry] {
        let prefix = entries[id].path == "/" ? "/" : entries[id].path + "/"
        return entries.filter { $0.id != id && $0.path.hasPrefix(prefix) }
    }

    public func save(to url: URL, overwrite: Bool = false) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".disk-atlas-export-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            _ = unlink(temporary.path)
        }
        try SnapshotJSONWriter.write(self) { try handle.write(contentsOf: $0) }
        try handle.close()
        try Task.checkCancellation()
        // Only the GUI passes overwrite after explicit replacement confirmation.
        let result = overwrite ? rename(temporary.path, url.path) : link(temporary.path, url.path)
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static let formatByteLimit = 2 * 1024 * 1024 * 1024
    static let decodeByteLimit = min(formatByteLimit, Int(ProcessInfo.processInfo.physicalMemory / 16))

    public static func load(from url: URL) throws -> Snapshot {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= formatByteLimit else {
            throw AtlasError.message("Нужен обычный файл снимка размером до 2 ГБ.")
        }
        try checkDecodeSize(info.fileSize ?? Int.max)
        return try decode(Data(contentsOf: url, options: .mappedIfSafe))
    }

    public static func decode(_ data: Data) throws -> Snapshot {
        guard data.count <= formatByteLimit else {
            throw AtlasError.message("Нужен обычный файл снимка размером до 2 ГБ.")
        }
        try checkDecodeSize(data.count)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var snapshot = try decoder.decode(Snapshot.self, from: data)
        guard snapshot.version == 1, !snapshot.entries.isEmpty, snapshot.entries[0].parent == nil,
            snapshot.entries[0].isDirectory, snapshot.entries[0].path == snapshot.root
        else { throw AtlasError.message("Неподдерживаемый или повреждённый снимок.") }
        try snapshot.validateEntries()
        snapshot.refreshFileKinds()
        return snapshot
    }

    private static func checkDecodeSize(_ count: Int) throws {
        // JSONDecoder retains the input, parse map and decoded entries at the same time.
        guard count <= decodeByteLimit else { throw AtlasError.message("Снимок слишком большой для доступной памяти.") }
    }
}

public enum AtlasError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self {
        case .message(let text): return L10n.text(text)
        }
    }
}

public func byteString(_ value: Int64) -> String {
    guard value >= 1000 else { return "\(value) B" }
    let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
    var amount = Double(value)
    var unit = 0
    while amount >= 1000 && unit < units.count - 1 {
        amount /= 1000
        unit += 1
    }
    let decimals = amount >= 100 ? 0 : amount >= 10 ? 1 : 2
    let number = String(format: "%.*f", decimals, amount)
    return "\(L10n.language == "ru" ? number.replacingOccurrences(of: ".", with: ",") : number) \(units[unit])"
}
