import Darwin
import XCTest

@testable import AtlasCore

final class FullVolumeScanTests: XCTestCase {
    func testSharedCloneBlocksDoNotInflateFolderTotals() throws {
        let root = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        for directory in [left, right] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let source = left.appendingPathComponent("source.bin")
        let clone = right.appendingPathComponent("copy.bin")
        let changed = right.appendingPathComponent("changed.bin")
        let ordinary = right.appendingPathComponent("ordinary.bin")
        let size = 1024 * 1024
        try Data(repeating: 0x47, count: size).write(to: source)
        try Data(repeating: 0x28, count: size).write(to: ordinary)
        guard clonefile(source.path, clone.path, 0) == 0 else { throw XCTSkip("APFS cloning unavailable") }
        XCTAssertEqual(clonefile(source.path, changed.path, 0), 0)
        let handle = try FileHandle(forWritingTo: changed)
        try handle.seek(toOffset: 256 * 1024)
        try handle.write(contentsOf: Data(repeating: 0x12, count: 64 * 1024))
        try handle.close()

        let scanner = DiskScanner()
        let snapshot = try scanner.scan(paths: [left.path, right.path])
        let files = Dictionary(uniqueKeysWithValues: snapshot.entries.filter { !$0.isDirectory }.map { ($0.name, $0) })
        XCTAssertEqual(snapshot.excludesSharedAPFSBlocks, true)
        XCTAssertEqual(snapshot.rootEntry.logicalBytes, Int64(size * 4))
        XCTAssertEqual(files["source.bin"]?.bytes, 0)
        XCTAssertEqual(files["copy.bin"]?.bytes, 0)
        XCTAssertEqual(files["ordinary.bin"]?.bytes, Int64(size))
        let changedBytes = try XCTUnwrap(files["changed.bin"]?.bytes)
        XCTAssertGreaterThan(changedBytes, 0)
        XCTAssertLessThan(changedBytes, Int64(size))
        XCTAssertEqual(snapshot.rootEntry.bytes, Int64(size) + changedBytes)
        XCTAssertEqual(try Snapshot.decode(Snapshot.encoder.encode(snapshot)).excludesSharedAPFSBlocks, true)
    }

    func testMemoryBudgetAndIndexCancellationStopWithoutResult() throws {
        let root = try Fixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = DiskScanner(memoryBudget: ScanMemoryBudget(limit: 0))
        XCTAssertThrowsError(try scanner.scan(path: root.path)) { XCTAssertTrue($0 is ScanMemoryError) }
        let snapshot = try DiskScanner().scan(path: root.path)
        let token = ScanCancellation()
        token.cancel()
        XCTAssertThrowsError(try PresentationIndex(snapshot, cancellation: token)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(try PresentationIndex(snapshot, cancellation: nil).snapshot.root, snapshot.root)
    }

    func testLegacySnapshotRetainsOriginalTotals() throws {
        let original = Fixtures.snapshot([15, 30])
        let restored = try Snapshot.decode(Snapshot.encoder.encode(original))
        XCTAssertNil(restored.excludesSharedAPFSBlocks)
        XCTAssertEqual(restored.rootEntry.bytes, original.rootEntry.bytes)
    }
}
