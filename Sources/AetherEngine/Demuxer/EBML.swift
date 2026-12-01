import Foundation

/// EBML (RFC 8794) element headers over bytes in memory, for the Matroska readers that look at a
/// source's own bytes (`SourcePrewarmPlan`, `MatroskaMVCConfiguration`). Every read is bounds-checked
/// against the buffer and malformed input returns nil.
enum EBML {

    static let idEBMLHeader: UInt64 = 0x1A45_DFA3
    static let idSegment: UInt64 = 0x1853_8067
    static let idSeekHead: UInt64 = 0x114D_9B74
    static let idSeek: UInt64 = 0x4DBB
    static let idSeekID: UInt64 = 0x53AB
    static let idSeekPosition: UInt64 = 0x53AC
    static let idCluster: UInt64 = 0x1F43_B675

    struct Element {
        let id: UInt64
        /// Nil for the unknown-size form, which only a Segment or Cluster uses.
        let size: UInt64?
        let headerLength: Int
    }

    static func readElement(_ data: Data, at offset: Int) -> Element? {
        guard let id = readID(data, at: offset),
              let size = readSize(data, at: offset + id.length)
        else { return nil }
        return Element(id: id.value, size: size.value, headerLength: id.length + size.length)
    }

    static func readID(_ data: Data, at offset: Int) -> (value: UInt64, length: Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let base = data.startIndex + offset
        let first = data[base]
        guard first != 0 else { return nil }
        var length = 0
        for i in 0..<4 where first & (0x80 >> UInt8(i)) != 0 {
            length = i + 1
            break
        }
        guard length > 0, offset + length <= data.count else { return nil }
        var value: UInt64 = 0
        for i in 0..<length { value = (value << 8) | UInt64(data[base + i]) }
        return (value, length)
    }

    static func readSize(_ data: Data, at offset: Int) -> (value: UInt64?, length: Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let base = data.startIndex + offset
        let first = data[base]
        guard first != 0 else { return nil }
        var length = 0
        for i in 0..<8 where first & (0x80 >> UInt8(i)) != 0 {
            length = i + 1
            break
        }
        guard length > 0, offset + length <= data.count else { return nil }
        var value = UInt64(first & (0xFF >> UInt8(length)))
        for i in 1..<length { value = (value << 8) | UInt64(data[base + i]) }
        // All value bits set is the unknown-length form.
        let unknown = (UInt64(1) << (7 * UInt64(length))) - 1
        return (value == unknown ? nil : value, length)
    }

    static func beUInt(_ data: Data, from: Int, to end: Int) -> UInt64? {
        guard from >= 0, end <= data.count, from < end, end - from <= 8 else { return nil }
        let base = data.startIndex
        var value: UInt64 = 0
        for i in from..<end { value = (value << 8) | UInt64(data[base + i]) }
        return value
    }

    /// Every `Seek` entry of a Matroska SeekHead whose body is `data[from..<end]`, in order: the level-1
    /// element it names (nil when the entry has no `SeekID`) and its `SeekPosition`, which is relative to
    /// the Segment's data start. A body cut short by the buffer's edge yields the entries that fit.
    static func seekEntries(_ data: Data, from: Int, to end: Int) -> [(id: UInt64?, position: Int64)] {
        var entries: [(id: UInt64?, position: Int64)] = []
        var offset = from
        while offset < end, let entry = readElement(data, at: offset) {
            guard let entrySize = entry.size else { return entries }
            let entryEnd = min(end, offset + entry.headerLength + Int(clamping: entrySize))
            if entry.id == idSeek {
                var seekID: UInt64?
                var position: Int64?
                var inner = offset + entry.headerLength
                while inner < entryEnd, let field = readElement(data, at: inner) {
                    guard let size = field.size else { break }
                    let valueStart = inner + field.headerLength
                    let valueEnd = min(entryEnd, valueStart + Int(clamping: size))
                    if field.id == idSeekID {
                        seekID = beUInt(data, from: valueStart, to: valueEnd)
                    } else if field.id == idSeekPosition {
                        position = beUInt(data, from: valueStart, to: valueEnd).map { Int64(clamping: $0) }
                    }
                    inner = valueStart + Int(clamping: size)
                }
                if let position, position >= 0 {
                    entries.append((seekID, position))
                }
            }
            offset = entryEnd > offset ? entryEnd : end
        }
        return entries
    }
}
