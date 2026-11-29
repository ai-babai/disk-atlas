import XCTest

@testable import AtlasCore

final class SnapshotArchiveTests: XCTestCase {
    func testHistoryWritesCompatibleJSONAcrossEntryAndChildrenBatches() async throws {
        let directory = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var snapshot = Fixtures.snapshot(Array(repeating: 37, count: 52_000))
        snapshot.roots = [snapshot.root]
        snapshot.excludesSharedAPFSBlocks = true
        snapshot.entries[1].created = snapshot.created
        snapshot.entries[1].cloudOnly = true
        snapshot.issues = [ScanIssue(path: snapshot.entries[1].path, message: "Путь: \"entries\":[] / \\ \u{0}\n🧪")]
        snapshot.issueCount = 1

        let history = ScanHistory(directory: directory)
        let record = try await history.archive(snapshot)
        let url = directory.appendingPathComponent(record.id.uuidString + ".atlas.lzfse")
        let archived = try Data(contentsOf: url)
        XCTAssertEqual(record.archiveBytes, Int64(archived.count))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let oldReader = try (archived as NSData).decompressed(using: .lzfse) as Data
        XCTAssertEqual(oldReader, try Snapshot.encoder.encode(snapshot))

        let loaded = try await history.load(record)
        XCTAssertEqual(loaded.entries[0].children, snapshot.entries[0].children)
        XCTAssertEqual(loaded.entries[1].created, snapshot.entries[1].created)
        XCTAssertEqual(loaded.entries[1].cloudOnly, true)
        XCTAssertEqual(loaded.excludesSharedAPFSBlocks, true)
    }

    func testLegacyArchivesUseTheUncompressedLimit() throws {
        let directory = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("old.atlas.lzfse")
        let snapshot = Fixtures.snapshot(Array(repeating: 1, count: 900))
        let json = try Snapshot.encoder.encode(snapshot)
        let compressed = try (json as NSData).compressed(using: .lzfse) as Data
        try compressed.write(to: url)

        let loaded = try SnapshotArchive.read(from: url, jsonLimit: json.count)
        XCTAssertEqual(loaded.entries.count, snapshot.entries.count)
        XCTAssertNil(loaded.excludesSharedAPFSBlocks)
        XCTAssertLessThan(compressed.count, json.count - 1)
        XCTAssertThrowsError(try SnapshotArchive.read(from: url, jsonLimit: json.count - 1))

        try compressed.dropLast().write(to: url)
        XCTAssertThrowsError(try SnapshotArchive.read(from: url))
    }

    func testOversizedFieldLeavesHistoryReadyForRetry() async throws {
        let directory = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = ScanHistory(directory: directory)
        let snapshot = Fixtures.snapshot([1])
        var oversized = snapshot
        oversized.issues = [ScanIssue(path: snapshot.root, message: String(repeating: "\u{0}", count: 180_000))]
        oversized.issueCount = 1

        do {
            _ = try await history.archive(oversized)
            XCTFail("Expected the oversized field to be refused")
        } catch AtlasError.message {
            let records = try await history.list()
            XCTAssertTrue(records.isEmpty)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
        let saved = try await history.archive(snapshot)
        let records = try await history.list()
        XCTAssertEqual(records.map(\.id), [saved.id])
    }

    func testSizeRefusalLeavesNoPartialArchiveAndPreservesExistingTarget() throws {
        let directory = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("new.atlas.lzfse")
        let snapshot = Fixtures.snapshot([91, 11])
        let jsonSize = try Snapshot.encoder.encode(snapshot).count

        XCTAssertThrowsError(try SnapshotArchive.write(snapshot, to: url, jsonLimit: jsonSize - 1))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        _ = try SnapshotArchive.write(snapshot, to: url, jsonLimit: jsonSize)
        let archived = try Data(contentsOf: url)
        XCTAssertThrowsError(try SnapshotArchive.write(Fixtures.snapshot([1]), to: url))
        XCTAssertEqual(try Data(contentsOf: url), archived)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent])
    }
}
