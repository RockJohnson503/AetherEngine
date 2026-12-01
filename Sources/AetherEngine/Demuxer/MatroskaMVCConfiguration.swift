import Foundation

/// The `mvcC` record a Matroska track declares: an ISO/IEC 14496-15 MVCDecoderConfigurationRecord in
/// the track's `BlockAdditionMapping` of type 'mvcC', holding the subset SPS and PPS of an H.264 MVC
/// dependent view. libavformat reads the Tracks element and drops a mapping type it does not know, so
/// this reads the source's own bytes. A muxer that keeps those sets in the stream declares none, and
/// the decoder then meets them there.
enum MatroskaMVCConfiguration {

    /// How much of the source is read first. A muxer that writes front to back puts Tracks here,
    /// right after the SeekHead and Info.
    static let headBytes = 64 * 1024

    /// The largest Tracks element read. A feature remux with dozens of audio and subtitle tracks
    /// declares tens of KB.
    static let maxTracksBytes = 1 << 20

    /// `BlockAddIDType` of an MVC configuration, the four-character code 'mvcC'.
    static let blockAddIDTypeMVCC: UInt64 = 0x6D76_6343

    private static let idTracks: UInt64 = 0x1654_AE6B
    private static let idTrackEntry: UInt64 = 0xAE
    private static let idCodecPrivate: UInt64 = 0x63A2
    private static let idBlockAdditionMapping: UInt64 = 0x41E4
    private static let idBlockAddIDType: UInt64 = 0x41E7
    private static let idBlockAddIDExtraData: UInt64 = 0x41ED

    /// The record of the track whose CodecPrivate is `codecPrivate`, nil when that track declares none or
    /// the source is not one this can read. libavformat keeps no Matroska track number, but it hands an
    /// AVC track's CodecPrivate (its avcC) over unchanged as the stream's extradata, so that names the track.
    ///
    /// - Parameter read: exactly `count` bytes of the source at `offset`, or nil.
    static func record(codecPrivate: [UInt8], sourceSize: Int64,
                       read: (_ offset: Int64, _ count: Int) -> Data?) -> [UInt8]? {
        guard sourceSize > 0, let head = read(0, Int(min(Int64(headBytes), sourceSize))),
              let tracks = tracksBody(head: head, sourceSize: sourceSize, read: read) else { return nil }
        return record(inTracks: tracks, codecPrivate: codecPrivate)
    }

    /// The `mvcC` payload of the first track in the body of a Tracks element that declares one and whose
    /// CodecPrivate is `codecPrivate` (empty for a track without).
    static func record(inTracks tracks: Data, codecPrivate: [UInt8]) -> [UInt8]? {
        func bytes(_ body: Range<Int>) -> Data.SubSequence {
            tracks[(tracks.startIndex + body.lowerBound)..<(tracks.startIndex + body.upperBound)]
        }
        for entry in children(tracks, in: 0..<tracks.count) where entry.id == idTrackEntry {
            var trackPrivate = 0..<0
            var record: [UInt8]?
            for field in children(tracks, in: entry.body) {
                if field.id == idCodecPrivate {
                    trackPrivate = field.body
                } else if field.id == idBlockAdditionMapping {
                    var type: UInt64?
                    var extraData: Range<Int>?
                    for item in children(tracks, in: field.body) {
                        if item.id == idBlockAddIDType {
                            type = EBML.beUInt(tracks, from: item.body.lowerBound, to: item.body.upperBound)
                        } else if item.id == idBlockAddIDExtraData {
                            extraData = item.body
                        }
                    }
                    if type == blockAddIDTypeMVCC, let extraData, !extraData.isEmpty {
                        record = [UInt8](bytes(extraData))
                    }
                }
            }
            if let record, bytes(trackPrivate).elementsEqual(codecPrivate) { return record }
        }
        return nil
    }

    /// The body of the Segment's Tracks element: out of the head when it starts there, else where the
    /// SeekHead says it is.
    private static func tracksBody(head: Data, sourceSize: Int64, read: (Int64, Int) -> Data?) -> Data? {
        guard let ebml = EBML.readElement(head, at: 0), ebml.id == EBML.idEBMLHeader, let ebmlSize = ebml.size,
              ebmlSize < UInt64(head.count) else { return nil }
        var offset = ebml.headerLength + Int(ebmlSize)
        var segmentDataStart: Int?
        // Void / CRC-32 between the EBML header and the Segment are legal.
        while offset < head.count, let element = EBML.readElement(head, at: offset) {
            if element.id == EBML.idSegment {
                segmentDataStart = offset + element.headerLength
                break
            }
            guard let size = element.size, size < UInt64(head.count - offset) else { return nil }
            offset += element.headerLength + Int(size)
        }
        guard let dataStart = segmentDataStart else { return nil }

        var tracksPosition: Int64?
        offset = dataStart
        while offset < head.count, let element = EBML.readElement(head, at: offset),
              element.id != EBML.idCluster, let size = element.size {
            let bodyStart = offset + element.headerLength
            if element.id == idTracks {
                return bytes(at: Int64(bodyStart), count: size, head: head, sourceSize: sourceSize, read: read)
            }
            if element.id == EBML.idSeekHead, tracksPosition == nil {
                let end = size < UInt64(head.count - bodyStart) ? bodyStart + Int(size) : head.count
                tracksPosition = EBML.seekEntries(head, from: bodyStart, to: end).first { $0.id == idTracks }?.position
            }
            guard size < UInt64(Int.max - bodyStart) else { break }
            offset = bodyStart + Int(size)
        }

        // Tracks behind the head or after the first Cluster: only the SeekHead can say where.
        guard let tracksPosition else { return nil }
        let (absolute, overflow) = Int64(dataStart).addingReportingOverflow(tracksPosition)
        // An element header is at most a four-byte ID and an eight-byte size.
        guard !overflow, absolute < sourceSize,
              let header = read(absolute, Int(min(12, sourceSize - absolute))),
              let element = EBML.readElement(header, at: 0), element.id == idTracks, let size = element.size
        else { return nil }
        return bytes(at: absolute + Int64(element.headerLength), count: size, head: head,
                     sourceSize: sourceSize, read: read)
    }

    /// `count` bytes at `start`, out of the head when they lie in it; nil past `maxTracksBytes` or the source.
    private static func bytes(at start: Int64, count: UInt64, head: Data, sourceSize: Int64,
                              read: (Int64, Int) -> Data?) -> Data? {
        guard count <= UInt64(maxTracksBytes), start >= 0, start <= sourceSize - Int64(count) else { return nil }
        let end = start + Int64(count)
        if end <= Int64(head.count) {
            return head.subdata(in: (head.startIndex + Int(start))..<(head.startIndex + Int(end)))
        }
        return read(start, Int(count))
    }

    /// The child elements of `data[range]` with their bodies, up to the first one that is malformed
    /// or runs past the range.
    private static func children(_ data: Data, in range: Range<Int>) -> [(id: UInt64, body: Range<Int>)] {
        var found: [(id: UInt64, body: Range<Int>)] = []
        var offset = range.lowerBound
        while offset < range.upperBound, let element = EBML.readElement(data, at: offset), let size = element.size {
            let start = offset + element.headerLength
            guard start <= range.upperBound, size <= UInt64(range.upperBound - start) else { break }
            let end = start + Int(size)
            found.append((element.id, start..<end))
            offset = end
        }
        return found
    }
}
