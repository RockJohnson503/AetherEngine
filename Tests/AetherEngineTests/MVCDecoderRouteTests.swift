import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// `LoadOptions.decodesMVCStereo` moves an H.264 MVC source from libavcodec to `MVCVideoDecoder` only when
/// the build, the load and the source all allow it; anything the MVC decoder cannot take plays the base view.
@Suite("Only an opted-in MVC source takes the MVC decoder, and the rest keeps the base view")
struct MVCDecoderRouteTests {

    @Test("only an opted-in, seekable, on-demand H.264 frame-sequence source takes the MVC decoder")
    func mvcDecoderRoute() {
        func takes(codec: AVCodecID = AV_CODEC_ID_H264, stereo: AVStereo3DType? = AV_STEREO3D_FRAMESEQUENCE,
                   optedIn: Bool = true, live: Bool = false, seekable: Bool = true) -> Bool {
            SoftwarePlaybackHost.shouldUseMVCDecoder(codecID: codec, stereo3DType: stereo, decodesMVCStereo: optedIn,
                                                     isLive: live, isSourceSeekable: seekable)
        }
        #expect(takes() == AetherEngine.OptionalComponent.mvcStereo.isBuiltIn)
        #expect(!takes(optedIn: false))
        #expect(!takes(live: true))
        #expect(!takes(seekable: false), "the mvcC record is read from the source's own bytes")
        #expect(!takes(stereo: AV_STEREO3D_SIDEBYSIDE))
        #expect(!takes(stereo: nil))
        #expect(!takes(codec: AV_CODEC_ID_HEVC), "MV-HEVC is the system's own stereo")
    }

    @Test("the GPU stages wrap the libavcodec decoder, never the MVC one")
    func frameStagesBypass() {
        #expect(!SoftwarePlaybackHost.bypassesFrameStages(SoftwareVideoDecoder()))
        #if MVCStereo
        #expect(SoftwarePlaybackHost.bypassesFrameStages(
            MVCVideoDecoder(dependentViews: MVCDependentViewTable(), mvcConfigurationRecord: nil)))
        #endif
    }

    @MainActor
    @Test("the decoder label names edge264 for an MVC session")
    func decoderLabel() {
        #expect(AetherEngine.videoDecoderLabel(codecID: AV_CODEC_ID_H264, isSoftware: true, isMVC: true)
                == "edge264 H264 MVC (SW)")
        #expect(AetherEngine.videoDecoderLabel(codecID: AV_CODEC_ID_H264, isSoftware: true) == "libavcodec H264 (SW)")
    }

    #if MVCStereo
    @Test("edge264 gets one to four workers")
    func workerCount() {
        #expect([0, 1, 3, 4, 10].map { MVCVideoDecoder.threadCount(activeProcessorCount: $0) } == [1, 1, 3, 4, 4])
    }

    @Test("what edge264 cannot decode is refused at open, so the host falls back to the base view")
    func refusesWhatItCannotDecode() throws {
        let cases: [(AVCodecID, AVPixelFormat, AVFieldOrder, Bool)] = [
            (AV_CODEC_ID_H264, AV_PIX_FMT_YUV420P, AV_FIELD_PROGRESSIVE, true),
            (AV_CODEC_ID_H264, AV_PIX_FMT_YUVJ420P, AV_FIELD_UNKNOWN, true),
            (AV_CODEC_ID_H264, AV_PIX_FMT_YUV420P10LE, AV_FIELD_PROGRESSIVE, false),
            (AV_CODEC_ID_H264, AV_PIX_FMT_YUV422P, AV_FIELD_PROGRESSIVE, false),
            (AV_CODEC_ID_H264, AV_PIX_FMT_YUV420P, AV_FIELD_TT, false),
            (AV_CODEC_ID_HEVC, AV_PIX_FMT_YUV420P, AV_FIELD_PROGRESSIVE, false),
        ]
        for (codec, format, fieldOrder, opens) in cases {
            let context = try #require(avformat_alloc_context())
            defer { avformat_free_context(context) }
            let stream = try #require(avformat_new_stream(context, nil))
            let parameters = try #require(stream.pointee.codecpar)
            parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            parameters.pointee.codec_id = codec
            parameters.pointee.format = format.rawValue
            parameters.pointee.field_order = fieldOrder
            parameters.pointee.width = 64
            parameters.pointee.height = 64
            let decoder = MVCVideoDecoder(dependentViews: MVCDependentViewTable(), mvcConfigurationRecord: nil)
            defer { decoder.close() }
            if opens {
                try decoder.open(stream: stream) { _, _, _ in }
            } else {
                #expect(throws: VideoDecoderError.self, "\(codec) \(format) \(fieldOrder)") {
                    try decoder.open(stream: stream) { _, _, _ in }
                }
            }
        }
    }
    #endif
}
