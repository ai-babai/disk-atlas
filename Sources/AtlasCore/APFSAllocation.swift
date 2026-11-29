import Darwin

/// APFS charges shared extents to every clone in st_blocks. Attribute only
/// exclusive blocks when the filesystem reports sharing.
struct APFSAllocation {
    private(set) var excludedBlocks = false

    static func forVolume(at path: String) -> APFSAllocation? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let isAPFS = withUnsafeBytes(of: info.f_fstypename) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!) == "apfs"
        }
        return isAPFS ? APFSAllocation() : nil
    }

    mutating func bytes(for path: String, allocated: Int64) -> Int64 {
        let sharingFlags = UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS)
        if let flags = Self.attribute(ATTR_CMNEXT_EXT_FLAGS, at: path), flags & sharingFlags == 0 { return allocated }
        // Asking APFS for private size can walk a file's extents. Only do it for
        // files whose extended flags mark sharing or can't establish its absence.
        let size = Int64(bitPattern: Self.attribute(ATTR_CMNEXT_PRIVATESIZE, at: path) ?? 0)
        let exclusive = min(allocated, max(0, size))
        if exclusive < allocated { excludedBlocks = true }
        return exclusive
    }

    private static func attribute(_ field: Int32, at path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(field)
        // Length (4), returned attribute_set_t (20), value (8).
        var buffer: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        return withUnsafeMutableBytes(of: &buffer) { data in
            let options = UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS)
            guard getattrlist(path, &request, data.baseAddress!, data.count, options) == 0,
                data.load(as: UInt32.self) == data.count,
                data.load(fromByteOffset: 20, as: attrgroup_t.self) & attrgroup_t(field) != 0
            else { return nil }
            return data.load(fromByteOffset: 24, as: UInt64.self)
        }
    }
}
