import Foundation

public struct BranchFacts: Sendable {
    public var folders = 0
    public var cloudFiles = 0
    public var cloudMetadataKnown = true
    public var partial = false
    init(entry: Entry, cancelled: Bool) {
        cloudMetadataKnown = entry.cloudOnly != nil
        cloudFiles = !entry.isDirectory && entry.cloudOnly == true ? 1 : 0
        partial = cancelled || (entry.isDirectory && entry.cloudOnly == true)
    }
    mutating func include(_ child: BranchFacts, directory: Bool) {
        folders += child.folders + (directory ? 1 : 0)
        cloudFiles += child.cloudFiles
        cloudMetadataKnown = cloudMetadataKnown && child.cloudMetadataKnown
        partial = partial || child.partial
    }
}

/// Aggregated once off-main; inspector selection never walks the tree or touches the filesystem.
public struct BranchFactsIndex: Sendable {
    private let values: [BranchFacts]
    public init(_ snapshot: Snapshot) { try! self.init(snapshot, check: {}) }

    init(_ snapshot: Snapshot, check: () throws -> Void) throws {
        let entries = snapshot.entries
        var values: [BranchFacts] = []
        values.reserveCapacity(entries.count)
        for entry in entries {
            if entry.id.isMultiple(of: 4096) { try check() }
            values.append(BranchFacts(entry: entry, cancelled: snapshot.cancelled))
        }
        for id in try Self.partialEntries(snapshot, check: check) { values[id].partial = true }
        for entry in entries.reversed() {
            if entry.id.isMultiple(of: 4096) { try check() }
            guard let parent = entry.parent else { continue }
            values[parent].include(values[entry.id], directory: entry.isDirectory)
        }
        if snapshot.issueCount > 0, !values.isEmpty { values[0].partial = true }
        self.values = values
    }
    private static func partialEntries(_ snapshot: Snapshot, check: () throws -> Void) throws -> Set<Int> {
        guard !snapshot.issues.isEmpty else { return [] }
        var candidates = Set<String>()
        for issue in snapshot.issues {
            var path = issue.path
            while !path.isEmpty && candidates.insert(path).inserted {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        // There are at most 200 retained scan issues. Index their ancestors only.
        var paths: [String: Int] = [:]
        for entry in snapshot.entries {
            if entry.id.isMultiple(of: 4096) { try check() }
            if candidates.contains(entry.path), paths[entry.path] == nil { paths[entry.path] = entry.id }
        }
        return Set(snapshot.issues.compactMap { nearestParent($0.path, paths: paths) })
    }
    private static func nearestParent(_ path: String, paths: [String: Int]) -> Int? {
        var current = path
        while true {
            if let id = paths[current] { return id }
            if current == "/" { return nil }
            current = (current as NSString).deletingLastPathComponent
            if current.isEmpty { return nil }
        }
    }
    public func facts(for id: Int) -> BranchFacts? { values.indices.contains(id) ? values[id] : nil }
}
