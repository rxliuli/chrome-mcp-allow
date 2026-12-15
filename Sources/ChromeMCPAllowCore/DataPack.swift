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
/// resource_count × (u16 id, u32 offset)          sorted by id
/// one 6-byte sentinel entry (u16 0, u32 file_size)
/// alias_count × (u16 alias_id, u16 entry_index)  sorted by alias_id; entry_index
///                                                indexes the resource entry array
/// concatenated string blob
/// ```
/// Each resource's string runs from its offset to the next larger resource offset (or the
/// end of the file); the sentinel's offset equals the file size. Strings may carry a UTF-8 BOM
/// and/or trailing NUL padding, both of which are stripped.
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

    private let bytes: [UInt8]
    private let resourceOffsets: [UInt16: UInt32]
    private let resourceOrder: [UInt16]
    private let aliasTargets: [UInt16: UInt16]
    private let sortedOffsets: [UInt32]

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 12 else { throw DataPackError.tooSmall }

        let version = DataPack.u32(bytes, 0)
        guard version == 5 else { throw DataPackError.unsupportedVersion(version) }
        let encoding = bytes[4]
        let resourceCount = Int(DataPack.u16(bytes, 8))
        let aliasCount = Int(DataPack.u16(bytes, 10))

        let resourcesStart = 12
        let sentinelStart = resourcesStart + resourceCount * 6
        let aliasesStart = sentinelStart + 6
        let dataStart = aliasesStart + aliasCount * 4
        guard dataStart <= bytes.count else { throw DataPackError.truncated }

        var resourceOffsets: [UInt16: UInt32] = [:]
        var resourceOrder: [UInt16] = []
        resourceOrder.reserveCapacity(resourceCount)
        resourceOffsets.reserveCapacity(resourceCount)
        for index in 0..<resourceCount {
            let base = resourcesStart + index * 6
            let id = DataPack.u16(bytes, base)
            let offset = DataPack.u32(bytes, base + 2)
            resourceOffsets[id] = offset
            resourceOrder.append(id)
        }

        var aliasTargets: [UInt16: UInt16] = [:]
        aliasTargets.reserveCapacity(aliasCount)
        for index in 0..<aliasCount {
            let base = aliasesStart + index * 4
            aliasTargets[DataPack.u16(bytes, base)] = DataPack.u16(bytes, base + 2)
        }

        self.version = version
        self.encoding = encoding
        self.resourceCount = resourceCount
        self.aliasCount = aliasCount
        self.dataStart = dataStart
        self.bytes = bytes
        self.resourceOffsets = resourceOffsets
        self.resourceOrder = resourceOrder
        self.aliasTargets = aliasTargets
        self.sortedOffsets = Array(Set(resourceOffsets.values)).sorted()
    }

    /// Resource IDs in table order (sorted by id).
    public var resourceIDs: [UInt16] { resourceOrder }
    /// Alias IDs in table order.
    public var aliasIDs: [UInt16] { aliasTargets.keys.sorted() }

    /// Resolves a resource ID, following the alias table when the ID is an alias.
    public func string(for id: UInt16) -> String? {
        if let offset = resourceOffsets[id] {
            return string(at: offset)
        }
        if let entryIndex = aliasTargets[id], Int(entryIndex) < resourceOrder.count,
            let offset = resourceOffsets[resourceOrder[Int(entryIndex)]]
        {
            return string(at: offset)
        }
        return nil
    }

    /// Number of resource entries (excludes aliases).
    public var entryCount: Int { resourceOrder.count }

    private func string(at offset: UInt32) -> String? {
        let start = Int(offset)
        guard start >= dataStart, start <= bytes.count else { return nil }
        var end = bytes.count
        var low = 0
        var high = sortedOffsets.count
        while low < high {
            let mid = (low + high) / 2
            if sortedOffsets[mid] <= offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low < sortedOffsets.count {
            end = Int(sortedOffsets[low])
        }
        guard end > start, end <= bytes.count else { return nil }
        var slice = bytes[start..<end]
        if slice.count >= 3, slice[slice.startIndex] == 0xEF, slice[slice.startIndex + 1] == 0xBB,
            slice[slice.startIndex + 2] == 0xBF
        {
            slice = slice.dropFirst(3)
        }
        while let last = slice.last, last == 0 {
            slice = slice.dropLast()
        }
        return String(bytes: slice, encoding: .utf8)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
