// Only with the MVCStereo trait (off by default).
#if MVCStereo
import Foundation
import CoreMedia
import CoreVideo
import IOSurface
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// `MVCVideoDecoder` end to end: packets in, base views out, each with the dependent view stored for
/// it. No encoder in the build writes MVC, so a real stream comes from `AETHER_MVC_FIXTURE`: a Matroska
/// file with an H.264 MVC track, such as a MakeMKV 3D remux, or a JVT conformance stream muxed with
/// `ffmpeg -i MVCDS-4.264 -c copy -bsf:v "setts=ts=N:time_base=1/25" -metadata:s:v stereo_mode=block_lr out.mkv`.
@Suite("The MVC decoder delivers both views")
struct MVCStereoDecodeTests {

    private final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var _delivered: [(base: CVPixelBuffer, dependent: CVPixelBuffer?)] = []
        private var _firstDependentViews = 0
        var delivered: [(base: CVPixelBuffer, dependent: CVPixelBuffer?)] {
            lock.lock(); defer { lock.unlock() }; return _delivered
        }
        var firstDependentViews: Int { lock.lock(); defer { lock.unlock() }; return _firstDependentViews }
        func deliver(_ base: CVPixelBuffer, _ dependent: CVPixelBuffer?) {
            lock.lock(); _delivered.append((base, dependent)); lock.unlock()
        }
        func firstDependentView() { lock.lock(); _firstDependentViews += 1; lock.unlock() }
    }

    private static func open(_ decoder: MVCVideoDecoder, stream: UnsafeMutablePointer<AVStream>,
                             table: MVCDependentViewTable) throws -> Frames {
        let frames = Frames()
        decoder.onFirstDependentView = { frames.firstDependentView() }
        // Read when the frame arrives, as a renderer drawing that frame would.
        try decoder.open(stream: stream) { buffer, _, _ in frames.deliver(buffer, table.dependentView(for: buffer)) }
        return frames
    }

    /// AE#435's clip declares `block_lr` but is plain H.264: the decode is the base view, and nothing
    /// tells the host there is a second eye.
    @Test("an H.264 track that only declares both views delivers its pictures without a dependent view")
    func declaredOnly() throws {
        let data = try #require(Data(base64Encoded: Issue435MultiviewCarriageTests.blockLRBase64,
                                     options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let table = MVCDependentViewTable()
        let decoder = MVCVideoDecoder(dependentViews: table, mvcConfigurationRecord: nil)
        defer { decoder.close() }
        let frames = try Self.open(decoder, stream: stream, table: table)
        while let packet = try demuxer.readPacket() {
            decoder.decode(packet: packet, epoch: nil)
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }
        decoder.drainForEndOfStream()
        #expect(frames.delivered.count == 5)
        #expect(frames.delivered.allSatisfy { $0.dependent == nil })
        #expect(frames.firstDependentViews == 0)
        let first = try #require(frames.delivered.first?.base)
        #expect(CVPixelBufferGetWidth(first) == 64 && CVPixelBufferGetHeight(first) == 64)
        #expect(Self.surfaceID(first) != nil, "the display path and the pairing both need a surface")
    }

    @Test("every picture of a real MVC stream comes with its dependent view, also after a flush that lost the sets",
          .enabled(if: ProcessInfo.processInfo.environment["AETHER_MVC_FIXTURE"] != nil),
          .timeLimit(.minutes(3)))
    func realStream() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AETHER_MVC_FIXTURE"])
        let demuxer = Demuxer()
        try demuxer.open(url: URL(fileURLWithPath: path))
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        #expect(AetherEngine.stereo3DType(stream: stream) == AV_STEREO3D_FRAMESEQUENCE)
        let codecpar = try #require(stream.pointee.codecpar)
        let codecPrivate = Array(UnsafeBufferPointer(start: codecpar.pointee.extradata,
                                                     count: Int(codecpar.pointee.extradata_size)))
        let record = demuxer.withSourceBytes { size, read in
            MatroskaMVCConfiguration.record(codecPrivate: codecPrivate, sourceSize: size, read: read)
        }
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        defer { for packet in packets { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) } }
        while let packet = try demuxer.readPacket() {
            if packet.pointee.stream_index == demuxer.videoStreamIndex && packets.count < 240 {
                packets.append(packet)
            } else {
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&owned)
            }
        }
        let first = try #require(packets.first)

        let table = MVCDependentViewTable()
        let decoder = MVCVideoDecoder(dependentViews: table, mvcConfigurationRecord: record)
        defer { decoder.close() }
        let frames = try Self.open(decoder, stream: stream, table: table)
        for packet in packets { decoder.decode(packet: packet, epoch: nil) }
        decoder.drainForEndOfStream()
        let pass = frames.delivered
        #expect(pass.count > 0)
        #expect(pass.allSatisfy { $0.dependent != nil })
        #expect(frames.firstDependentViews == 1)
        for (base, dependent) in pass {
            guard let dependent else { continue }
            #expect(CVPixelBufferGetWidth(dependent) == CVPixelBufferGetWidth(base))
            #expect(CVPixelBufferGetHeight(dependent) == CVPixelBufferGetHeight(base))
            #expect(Self.surfaceID(dependent) != Self.surfaceID(base), "each view has its own pool")
        }

        // A seek back to the start: the first access unit without its in-band sets, so the decode
        // depends on the replay.
        decoder.flush()
        let stripped = try Self.withoutParameterSets(first)
        defer { var owned: UnsafeMutablePointer<AVPacket>? = stripped; av_packet_free(&owned) }
        decoder.decode(packet: stripped, epoch: decoder.feedEpoch)
        for packet in packets.dropFirst() { decoder.decode(packet: packet, epoch: decoder.feedEpoch) }
        decoder.drainForEndOfStream()
        let again = frames.delivered.dropFirst(pass.count)
        #expect(again.count == pass.count)
        #expect(again.allSatisfy { $0.dependent != nil })
        #expect(frames.firstDependentViews == 1, "once per open")
    }

    private static func surfaceID(_ buffer: CVPixelBuffer) -> IOSurfaceID? {
        CVPixelBufferGetIOSurface(buffer).map { IOSurfaceGetID($0.takeUnretainedValue()) }
    }

    /// A copy of `packet` (length-prefixed NAL units, as Matroska carries them) without its SPS, subset
    /// SPS and PPS.
    private static func withoutParameterSets(_ packet: UnsafeMutablePointer<AVPacket>) throws -> UnsafeMutablePointer<AVPacket> {
        let bytes = Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
        var kept: [UInt8] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= bytes.count - offset - 4 else { break }
            if ![7, 8, 15].contains(bytes[offset + 4] & 0x1F) {
                kept += bytes[offset..<(offset + 4 + length)]
            }
            offset += 4 + length
        }
        let copy = try #require(av_packet_alloc())
        #expect(av_new_packet(copy, Int32(kept.count)) == 0)
        kept.withUnsafeBufferPointer { copy.pointee.data.update(from: $0.baseAddress!, count: kept.count) }
        copy.pointee.pts = packet.pointee.pts
        copy.pointee.dts = packet.pointee.dts
        copy.pointee.flags = packet.pointee.flags
        copy.pointee.stream_index = packet.pointee.stream_index
        return copy
    }
}
#endif
