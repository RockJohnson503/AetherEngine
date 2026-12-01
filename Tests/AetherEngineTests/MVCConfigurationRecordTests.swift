import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
@testable import AetherEngine

/// An H.264 MVC track in Matroska (a 3D Blu-ray remux) can declare the dependent view's subset SPS and
/// PPS in a `BlockAdditionMapping` of type 'mvcC'. libavformat parses the Tracks element and drops a
/// mapping type it does not know, so `MatroskaMVCConfiguration` reads the source's own bytes through
/// `Demuxer.withSourceBytes`. The files here are built in the test: no muxer in the build writes an mvcC
/// mapping, and the reader only looks at the element layout.
@Suite("An MVC track's mvcC record is read from the Matroska source")
struct MVCConfigurationRecordTests {

    private static let mvcC: [UInt8] = [0x01, 0x76, 0x00, 0x28, 0xFF, 0xE1, 0x00, 0x05,
                                        0x6F, 0x76, 0x00, 0x28, 0x40, 0x01, 0x00, 0x02, 0x68, 0x48]
    private static let dvcC: UInt64 = 0x6476_6343
    /// Two tracks' CodecPrivate. The reader only compares them.
    private static let avcC1: [UInt8] = [0x01, 0x64, 0x00, 0x28, 0xFF, 0xE1]
    private static let avcC2: [UInt8] = [0x01, 0x64, 0x00, 0x29, 0xFF, 0xE1]

    // MARK: - The Tracks walk

    @Test("the record of the track with the stream's CodecPrivate is taken from a head that holds Tracks")
    func recordInTheHead() {
        let tracks = Self.trackEntry(number: 1, codecPrivate: Self.avcC1, mappings: [])
            + Self.trackEntry(number: 2, codecPrivate: Self.avcC2,
                              mappings: [(MatroskaMVCConfiguration.blockAddIDTypeMVCC, Self.mvcC)])
        let file = Self.file(tracks: tracks)
        let reads = ReadLog(file)
        #expect(MatroskaMVCConfiguration.record(codecPrivate: Self.avcC2, sourceSize: Int64(file.count),
                                                read: reads.read) == Self.mvcC)
        #expect(reads.counts == [file.count], "the head is the whole file here, read once")
        #expect(MatroskaMVCConfiguration.record(codecPrivate: Self.avcC1, sourceSize: Int64(file.count),
                                                read: reads.read) == nil, "a track that declares nothing")
        #expect(MatroskaMVCConfiguration.record(codecPrivate: [], sourceSize: Int64(file.count),
                                                read: reads.read) == nil, "no track without a CodecPrivate")
    }

    @Test("a mapping of another type is not taken for the record")
    func otherMappingTypeIsNotTheRecord() {
        let tracks = Self.trackEntry(number: 1, codecPrivate: Self.avcC1, mappings: [(Self.dvcC, [0x01, 0x00, 0x10])])
        #expect(MatroskaMVCConfiguration.record(inTracks: Data(tracks), codecPrivate: Self.avcC1) == nil)
        let both = Self.trackEntry(number: 1, codecPrivate: Self.avcC1, mappings: [
            (Self.dvcC, [0x01, 0x00, 0x10]), (MatroskaMVCConfiguration.blockAddIDTypeMVCC, Self.mvcC),
        ])
        #expect(MatroskaMVCConfiguration.record(inTracks: Data(both), codecPrivate: Self.avcC1) == Self.mvcC)
    }

    @Test("Tracks past the head is found through the SeekHead, with bounded reads")
    func tracksPastTheHead() {
        let tracks = Self.trackEntry(number: 1, codecPrivate: Self.avcC1,
                                     mappings: [(MatroskaMVCConfiguration.blockAddIDTypeMVCC, Self.mvcC)])
        let file = Self.file(tracks: tracks, voidBeforeTracks: MatroskaMVCConfiguration.headBytes + 1000)
        let reads = ReadLog(file)
        #expect(MatroskaMVCConfiguration.record(codecPrivate: Self.avcC1, sourceSize: Int64(file.count),
                                                read: reads.read) == Self.mvcC)
        // The head, the Tracks element header, its body. Never the bytes in between.
        #expect(reads.counts == [MatroskaMVCConfiguration.headBytes, 12, tracks.count])
    }

    @Test("a source that is not Matroska, or is cut short, yields no record")
    func malformedSourcesYieldNothing() {
        let tracks = Self.trackEntry(number: 1, codecPrivate: Self.avcC1,
                                     mappings: [(MatroskaMVCConfiguration.blockAddIDTypeMVCC, Self.mvcC)])
        let file = Self.file(tracks: tracks)
        for bad in [Data("RIFF....AVI LIST".utf8), Data(), file.prefix(file.count / 2)] {
            #expect(MatroskaMVCConfiguration.record(codecPrivate: Self.avcC1, sourceSize: Int64(bad.count),
                                                    read: ReadLog(bad).read) == nil)
        }
        // A declared size past the source: the reader is refused, the walk gives up.
        #expect(MatroskaMVCConfiguration.record(codecPrivate: Self.avcC1, sourceSize: Int64(file.count) * 2,
                                                read: ReadLog(file).read) == nil)
        // A TrackEntry cut short by the end of Tracks is not read.
        var cut = tracks
        cut.removeLast(4)
        #expect(MatroskaMVCConfiguration.record(inTracks: Data(cut), codecPrivate: Self.avcC1) == nil)
    }

    // MARK: - Through the demuxer

    /// The whole path the host takes: libavformat opens the file, the stream's extradata is its track's
    /// CodecPrivate, and `withSourceBytes` reads the record without moving the demuxer.
    @Test("the stream's extradata finds its track's record, and its packets are still there")
    func throughTheDemuxer() throws {
        let file = try Self.openableFile(mappings: [(MatroskaMVCConfiguration.blockAddIDTypeMVCC, Self.mvcC)])
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: file), formatHint: "matroska")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let codecpar = try #require(stream.pointee.codecpar)
        let extradata = Array(UnsafeBufferPointer(start: codecpar.pointee.extradata,
                                                  count: Int(codecpar.pointee.extradata_size)))
        #expect(stream.pointee.index == 1, "behind the subtitle track")

        let record = demuxer.withSourceBytes { size, read in
            MatroskaMVCConfiguration.record(codecPrivate: extradata, sourceSize: size, read: read)
        }
        #expect(record == Self.mvcC)

        let packet = try #require(try demuxer.readPacket())
        defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) }
        #expect(packet.pointee.stream_index == demuxer.videoStreamIndex)
    }

    @Test("reading the source's bytes mid-stream leaves the packet sequence as it was")
    func sourceBytesLeavePacketsAlone() throws {
        let data = try #require(Data(base64Encoded: Issue435MultiviewCarriageTests.blockLRBase64,
                                     options: .ignoreUnknownCharacters))
        func packets(peekingAfter peek: Int?) throws -> [[UInt8]] {
            let demuxer = Demuxer()
            try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
            defer { demuxer.close() }
            var seen: [[UInt8]] = []
            while let packet = try demuxer.readPacket() {
                seen.append(Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size))))
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&owned)
                guard seen.count == peek else { continue }
                let head = demuxer.withSourceBytes { size, read in read(0, 16).map { (size, $0) } }
                #expect(head?.0 == Int64(data.count))
                #expect(head?.1 == data.prefix(16))
                // Past the end is refused, not cut short, and the refusal latches nothing.
                #expect(demuxer.withSourceBytes { size, read in read(size - 4, 8) } == nil)
            }
            return seen
        }
        let plain = try packets(peekingAfter: nil)
        #expect(plain.count == 5)
        #expect(try packets(peekingAfter: 2) == plain)
    }

    // MARK: - Fixtures

    private final class ReadLog {
        let data: Data
        private(set) var counts: [Int] = []
        init(_ data: Data) { self.data = data }
        func read(_ offset: Int64, _ count: Int) -> Data? {
            counts.append(count)
            guard offset >= 0, count > 0, offset + Int64(count) <= Int64(data.count) else { return nil }
            return data.subdata(in: Int(offset)..<(Int(offset) + count))
        }
    }

    /// An EBML element with an eight-byte size, the widest form, so a size never has to be re-encoded.
    private static func element(_ id: UInt64, _ body: [UInt8]) -> [UInt8] {
        var idBytes: [UInt8] = []
        var rest = id
        repeat {
            idBytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        } while rest > 0
        let size = UInt64(body.count)
        return idBytes + [0x01] + (0..<7).reversed().map { UInt8((size >> (8 * UInt64($0))) & 0xFF) } + body
    }

    private static func uint(_ id: UInt64, _ value: UInt64, width: Int = 4) -> [UInt8] {
        element(id, (0..<width).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xFF) })
    }

    private static func mapping(_ type: UInt64, _ extraData: [UInt8]) -> [UInt8] {
        element(0x41E4, uint(0x41E7, type) + element(0x41ED, extraData))
    }

    private static func trackEntry(number: UInt64, codecPrivate: [UInt8], mappings: [(UInt64, [UInt8])]) -> [UInt8] {
        element(0xAE, uint(0xD7, number, width: 1) + element(0x86, Array("V_MPEG4/ISO/AVC".utf8))
                + element(0x63A2, codecPrivate) + mappings.flatMap { mapping($0.0, $0.1) })
    }

    /// EBML header, then a Segment of SeekHead (pointing at Tracks), Info, an optional Void, Tracks and
    /// an empty Cluster.
    private static func file(tracks: [UInt8], voidBeforeTracks gap: Int = 0, cluster: [UInt8] = []) -> Data {
        let ebmlHeader = element(0x1A45_DFA3, element(0x4282, Array("matroska".utf8)))
        let info = element(0x1549_A966, uint(0x2A_D7B1, 1_000_000))
        let void = gap > 0 ? element(0xEC, [UInt8](repeating: 0, count: gap)) : []
        func seekHead(_ tracksPosition: UInt64) -> [UInt8] {
            element(0x114D_9B74, element(0x4DBB, element(0x53AB, [0x16, 0x54, 0xAE, 0x6B])
                                         + uint(0x53AC, tracksPosition, width: 8)))
        }
        let tracksPosition = UInt64(seekHead(0).count + info.count + void.count)
        let body = seekHead(tracksPosition) + info + void + element(0x1654_AE6B, tracks)
            + element(0x1F43_B675, uint(0xE7, 0) + cluster)
        return Data(ebmlHeader + element(0x1853_8067, body))
    }

    /// A file libavformat opens: a subtitle track, then the video track of the AE#435 clip (its avcC and
    /// first frame) carrying `mappings`.
    private static func openableFile(mappings: [(UInt64, [UInt8])]) throws -> Data {
        let source = try #require(Data(base64Encoded: Issue435MultiviewCarriageTests.blockLRBase64,
                                       options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: source), formatHint: "matroska")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let codecpar = try #require(stream.pointee.codecpar)
        let avcC = Array(UnsafeBufferPointer(start: codecpar.pointee.extradata,
                                             count: Int(codecpar.pointee.extradata_size)))
        let packet = try #require(try demuxer.readPacket())
        defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) }
        let frame = Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))

        let subtitle = element(0xAE, uint(0xD7, 1, width: 1) + uint(0x83, 0x11, width: 1)
                               + element(0x86, Array("S_TEXT/UTF8".utf8)))
        let video = element(0xAE, uint(0xD7, 2, width: 1) + uint(0x83, 1, width: 1)
                            + element(0x86, Array("V_MPEG4/ISO/AVC".utf8)) + element(0x63A2, avcC)
                            + mappings.flatMap { mapping($0.0, $0.1) }
                            + element(0xE0, uint(0xB0, 64, width: 2) + uint(0xBA, 64, width: 2)
                                      + uint(0x53B8, 13, width: 1)))
        // SimpleBlock: track number 2 (one-byte vint), relative timestamp, keyframe flag, the frame.
        let block = element(0xA3, [0x82, 0x00, 0x00, 0x80] + frame)
        return file(tracks: subtitle + video, cluster: block)
    }
}
