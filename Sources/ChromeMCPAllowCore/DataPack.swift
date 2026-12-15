import Foundation

/// Reader for Chromium's DataPack v5 files — the format of Chrome's
/// `<locale>.lproj/locale.pak` resources.
///
/// Layout (little-endian, verified against Chrome 159 locale.pak files):
/// ```
/// u32   version (5)
/// u8    encoding (1 = UTF-8, 0 = binary)
/// u8[3] reserved (zero)
/// u16   resource_count
/// u16   alias_count
/// resource_count × (u16 id, u32 offset)          sorted by id, non-decreasing offsets
/// one 6-byte sentinel entry (u16 0, u32 file_size)
/// alias_count × (u16 alias_id, u16 entry_index)  sorted by alias_id; entry_index
///                                                indexes the resource entry array
/// concatenated string blob
/// ```
/// Lookup operates directly over the backing `Data` via binary search on the sorted resource
/// and alias tables — zero full-file byte array copies and zero per-file dictionary allocations.
public struct DataPack {
    public enum DataPackError: Error, Equatable {
        case tooSmall
        case unsupportedVersion(UInt32)
        case truncated
    }

    public let version: UInt32
    public let encoding: UInt8
    public let resourceCount: Int
    public let aliasCount: Int
    public let dataStart: Int

    private let data: Data
    private let resourcesStart: Int
    private let aliasesStart: Int

    public init(data: Data) throws {
        guard data.count >= 12 else { throw DataPackError.tooSmall }

        let version = DataPack.u32(data, 0)
        guard version == 5 else { throw DataPackError.unsupportedVersion(version) }
        let encoding = data[data.startIndex + 4]
        let resourceCount = Int(DataPack.u16(data, 8))
        let aliasCount = Int(DataPack.u16(data, 10))

        let resourcesStart = 12
        let sentinelStart = resourcesStart + resourceCount * 6
        let aliasesStart = sentinelStart + 6
        let dataStart = aliasesStart + aliasCount * 4
        guard dataStart <= data.count else { throw DataPackError.truncated }

        self.version = version
        self.encoding = encoding
        self.resourceCount = resourceCount
        self.aliasCount = aliasCount
        self.dataStart = dataStart
        self.data = data
        self.resourcesStart = resourcesStart
        self.aliasesStart = aliasesStart
    }

    /// Resource IDs in table order (sorted by id).
    public var resourceIDs: [UInt16] {
        var ids: [UInt16] = []
        ids.reserveCapacity(resourceCount)
        for index in 0..<resourceCount {
            ids.append(resourceID(at: index))
        }
        return ids
    }

    /// Alias IDs in table order.
    public var aliasIDs: [UInt16] {
        var ids: [UInt16] = []
        ids.reserveCapacity(aliasCount)
        for index in 0..<aliasCount {
            ids.append(aliasID(at: index))
        }
        return ids
    }

    /// Resolves a resource ID, following the alias table when the ID is an alias.
    public func string(for id: UInt16) -> String? {
        if let entryIndex = findResourceEntryIndex(for: id) {
            return string(atEntryIndex: entryIndex)
        }
        if let entryIndex = findAliasTargetIndex(for: id), entryIndex < resourceCount {
            return string(atEntryIndex: entryIndex)
        }
        return nil
    }

    /// Number of resource entries (excludes aliases).
    public var entryCount: Int { resourceCount }

    // MARK: - Table readers (zero-copy over backing Data)

    private func resourceID(at index: Int) -> UInt16 {
        DataPack.u16(data, resourcesStart + index * 6)
    }

    private func resourceOffset(at index: Int) -> UInt32 {
        DataPack.u32(data, resourcesStart + index * 6 + 2)
    }

    private func aliasID(at index: Int) -> UInt16 {
        DataPack.u16(data, aliasesStart + index * 4)
    }

    private func aliasTargetIndex(at index: Int) -> Int {
        Int(DataPack.u16(data, aliasesStart + index * 4 + 2))
    }

    private func findResourceEntryIndex(for id: UInt16) -> Int? {
        var low = 0
        var high = resourceCount
        while low < high {
            let mid = low + (high - low) / 2
            let midID = resourceID(at: mid)
            if midID == id { return mid }
            if midID < id {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return nil
    }

    private func findAliasTargetIndex(for id: UInt16) -> Int? {
        var low = 0
        var high = aliasCount
        while low < high {
            let mid = low + (high - low) / 2
            let midID = aliasID(at: mid)
            if midID == id { return aliasTargetIndex(at: mid) }
            if midID < id {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return nil
    }

    private func string(atEntryIndex entryIndex: Int) -> String? {
        let offset = resourceOffset(at: entryIndex)
        let start = Int(offset)
        guard start >= dataStart, start <= data.count else { return nil }

        // Offsets in DataPack v5 are non-decreasing and followed by the sentinel (index == resourceCount)
        // whose offset equals the file size. Advance past any zero-length neighbors sharing the same offset.
        var end = data.count
        var nextIndex = entryIndex + 1
        while nextIndex <= resourceCount {
            let candidate = resourceOffset(at: nextIndex)
            if candidate > offset {
                end = Int(candidate)
                break
            }
            nextIndex += 1
        }
        guard end > start, end <= data.count else { return nil }

        var sliceStart = data.startIndex + start
        var sliceEnd = data.startIndex + end
        if sliceEnd - sliceStart >= 3,
            data[sliceStart] == 0xEF,
            data[sliceStart + 1] == 0xBB,
            data[sliceStart + 2] == 0xBF
        {
            sliceStart += 3
        }
        while sliceEnd > sliceStart, data[sliceEnd - 1] == 0 {
            sliceEnd -= 1
        }
        return String(data: data[sliceStart..<sliceEnd], encoding: .utf8)
    }

    private static func u16(_ data: Data, _ offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}
