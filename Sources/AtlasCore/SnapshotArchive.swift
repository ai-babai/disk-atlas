import Compression
import Darwin
import Foundation

enum SnapshotArchive {
    static func write(_ snapshot: Snapshot, to target: URL, jsonLimit: Int = Snapshot.decodeByteLimit) throws -> Int64 {
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let fd = temporary.withUnsafeFileSystemRepresentation {
            open($0!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        var compressedBytes: Int64 = 0
        let filter = try OutputFilter(.compress, using: .lzfse) { data in
            guard let data else { return }
            try output.write(contentsOf: data)
            compressedBytes += Int64(data.count)
        }
        try SnapshotJSONWriter.write(snapshot, jsonLimit: jsonLimit) { try filter.write($0) }
        try filter.finalize()
        try output.close()
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: target)
        return compressedBytes
    }

    static func read(from source: URL, jsonLimit: Int = Snapshot.decodeByteLimit) throws -> Snapshot {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let filter = try InputFilter(.decompress, using: .lzfse) { try input.read(upToCount: $0) }
        var json = Data()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try filter.readData(ofLength: 64 * 1024), !chunk.isEmpty else { return false }
            try SnapshotJSONWriter.checkSize(chunk.count, after: json.count, limit: jsonLimit)
            json.append(chunk)
            return true
        }) {}
        return try Snapshot.decode(json)
    }
}

struct SnapshotJSONWriter {
    fileprivate static func checkSize(_ count: Int, after total: Int, limit: Int) throws {
        guard count <= Snapshot.formatByteLimit - total else {
            throw AtlasError.message("Нужен обычный файл снимка размером до 2 ГБ.")
        }
        guard count <= limit - total else { throw AtlasError.message("Снимок слишком большой для доступной памяти.") }
    }

    // Bound JSONEncoder's working set before encoding each slice. Include worst-case
    // string escaping and signed decimal Int values in the estimates.
    private static let batchBytes = 1024 * 1024
    private let encoder = Snapshot.encoder
    private let append: (Data) throws -> Void

    static func write(
        _ snapshot: Snapshot, jsonLimit: Int = Snapshot.formatByteLimit, to sink: @escaping (Data) throws -> Void
    ) throws {
        try Task.checkCancellation()
        var jsonBytes = 0
        let writer = Self { data in
            try checkSize(data.count, after: jsonBytes, limit: jsonLimit)
            try sink(data)
            jsonBytes += data.count
        }
        try writer.write(snapshot)
    }

    private func write(_ snapshot: Snapshot) throws {
        guard Self.stringBytes(snapshot.root) <= Self.batchBytes else { throw Self.tooLarge }
        var metadata = snapshot
        metadata.entries = []
        metadata.issues = []
        metadata.roots = snapshot.roots.map { _ in [] }
        var header = try encoder.encode(metadata)
        try replaceEmptyArray("entries", in: &header) {
            try writeArray(snapshot.entries, estimatedBytes: Self.entryBytes, oversized: writeWideEntry)
        }
        try replaceEmptyArray("issues", in: &header) {
            try writeArray(snapshot.issues) { 64 + Self.stringBytes($0.path) + Self.stringBytes($0.message) }
        }
        if let roots = snapshot.roots {
            try replaceEmptyArray("roots", in: &header) { try writeArray(roots, estimatedBytes: Self.stringBytes) }
        }
        try append(header)
    }

    private func writeWideEntry(_ entry: Entry) throws {
        guard Self.entryBytesWithoutChildren(entry) <= Self.batchBytes else { throw Self.tooLarge }
        var metadata = entry
        metadata.children = []
        var header = try encoder.encode(metadata)
        try replaceEmptyArray("children", in: &header) { try writeArray(entry.children) { _ in 21 } }
        try append(header)
    }

    private func replaceEmptyArray(_ key: String, in remainder: inout Data, writeArray: () throws -> Void) throws {
        // Match the quoted key and colon in compact JSON. Quoted text inside any
        // string field is escaped, so it cannot match this marker.
        let marker = Data("\"\(key)\":[]".utf8)
        guard let range = remainder.range(of: marker) else {
            throw AtlasError.message("Неподдерживаемый или повреждённый снимок.")
        }
        try append(remainder[..<(range.upperBound - 2)])
        try writeArray()
        remainder = remainder[range.upperBound...]
    }

    private func writeArray<Element: Encodable>(
        _ values: [Element], estimatedBytes: (Element) -> Int, oversized: ((Element) throws -> Void)? = nil
    ) throws {
        try append(Data("[".utf8))
        var start = values.startIndex
        while start < values.endIndex {
            try Task.checkCancellation()
            var end = start
            var bytes = 2
            while end < values.endIndex {
                let estimate = estimatedBytes(values[end])
                guard estimate <= Self.batchBytes - bytes else { break }
                bytes += estimate
                end += 1
            }
            if start > values.startIndex { try append(Data(",".utf8)) }
            if start == end {
                guard let oversized else { throw Self.tooLarge }
                try autoreleasepool { try oversized(values[start]) }
                start += 1
            } else {
                try autoreleasepool {
                    let batch = try encoder.encode(Array(values[start..<end]))
                    try append(batch.dropFirst().dropLast())
                }
                start = end
            }
        }
        try append(Data("]".utf8))
    }

    private static func stringBytes(_ value: String) -> Int { 3 + 6 * min(value.utf8.count, batchBytes) }

    private static func entryBytesWithoutChildren(_ entry: Entry) -> Int {
        512 + stringBytes(entry.name) + stringBytes(entry.path)
    }

    private static func entryBytes(_ entry: Entry) -> Int {
        entryBytesWithoutChildren(entry) + 21 * min(entry.children.count, batchBytes)
    }

    private static var tooLarge: AtlasError { .message("Не удалось выделить память.") }
}
