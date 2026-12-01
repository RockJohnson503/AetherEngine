// Only with the MVCStereo trait (off by default).
#if MVCStereo
import Foundation
import CoreMedia
import CoreVideo
import Edge264MVC
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// H.264 MVC (Blu-ray 3D) through edge264-mvc: both views of every access unit decoded, the base view
/// delivered as the frame, the dependent view stored in `dependentViews` against the base buffer for a
/// renderer that draws both eyes. libavcodec decodes the base view alone; the 2D route stays on it.
///
/// edge264 returns frames in display order, already cropped, as 8-bit 4:2:0 planes it owns until the
/// frame is released; each view is converted into its own NV12 pool, so a base surface's entry is
/// overwritten as that pool cycles and never points at a view of another picture.
///
/// No A53 captions or HDR10+: the frames come with neither.
final class MVCVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {

    var onFrame: DecodedFrameHandler?
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
    /// Fires once per open (decode thread), on the first frame that carries a dependent view: the
    /// stream really is MVC, not an H.264 track that only declared it.
    var onFirstDependentView: (@Sendable () -> Void)?

    /// Rounds of `AGAIN` a single NAL may take. edge264 makes progress on every round (a frame comes
    /// out or an unusable picture is dropped), so reaching this means the decoder is wedged.
    static let maxSendRounds = 64

    private let dependentViews: MVCDependentViewTable
    private let mvcConfigurationRecord: [UInt8]?

    /// Guards the edge264 decoder (one thread at a time per decoder) and everything `emit` touches.
    private let lock = NSLock()
    private var decoder: OpaquePointer?
    private var framing: VideoNALFraming = .annexB
    private var timeBase = AVRational(num: 1, den: 90000)
    /// edge264 loses the parameter sets with the pictures on a flush, and a seek lands on an IDR
    /// whose sets went by long before; the next packet replays them first.
    private var parameterSets = MVCParameterSets()
    private var needsParameterSets = false

    private var swsContext: UnsafeMutablePointer<SwsContext>?
    /// An AVFrame that only points at edge264's planes, so `SoftwareVideoDecoder.scale` can read them.
    private var planeFrame: UnsafeMutablePointer<AVFrame>?
    private var basePool: CVPixelBufferPool?
    private var dependentPool: CVPixelBufferPool?
    private var poolWidth: Int32 = 0
    private var poolHeight: Int32 = 0
    private var outputFormat = SoftwareVideoDecoder.OutputFormat(tenBit: false, fullRange: false)
    /// Colour, chroma siting and pixel aspect, fixed per stream and written on both views.
    private var attachments: [CFString: Any] = [:]
    private var decodedFormat: DecodedVideoFormat?
    private var reportedFormat = false
    private var firedFirstDependentView = false
    private var loggedSendResults: Set<Int> = []
    private var loggedUnsupportedFrame = false

    private let skipLock = NSLock()
    private var _skipUntilPTS: CMTime?
    private var _framesDecoded: UInt64 = 0
    /// Guarded by `skipLock`, not `lock`: `emit` runs with `lock` held.
    var skipUntilPTS: CMTime? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _skipUntilPTS }
        set { skipLock.lock(); _skipUntilPTS = newValue; skipLock.unlock() }
    }
    var framesDecoded: UInt64 {
        skipLock.lock(); defer { skipLock.unlock() }; return _framesDecoded
    }

    /// AE#492: guarded by `lock`, the same one `flush()` and `decode(packet:epoch:)` take.
    private var _feedEpoch: UInt64 = 0
    var feedEpoch: UInt64 {
        lock.lock(); defer { lock.unlock() }; return _feedEpoch
    }

    /// - Parameter mvcConfigurationRecord: the track's `mvcC` record (`MatroskaMVCConfiguration`),
    ///   nil when the stream carries its subset SPS and PPS in band.
    init(dependentViews: MVCDependentViewTable, mvcConfigurationRecord: [UInt8]?) {
        self.dependentViews = dependentViews
        self.mvcConfigurationRecord = mvcConfigurationRecord
    }

    deinit {
        close()
    }

    /// A playback decode of two 1080p views at film rate needs few workers; edge264's own default
    /// (three per CPU) would compete with the rest of the pipeline.
    nonisolated static func threadCount(activeProcessorCount: Int) -> Int32 {
        Int32(max(1, min(4, activeProcessorCount)))
    }

    /// Throws `unsupportedConfiguration` for anything edge264 cannot take (not 8-bit 4:2:0
    /// progressive H.264), so the host opens the libavcodec decoder instead.
    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        guard let codecpar = stream.pointee.codecpar else { throw VideoDecoderError.noCodecParameters }
        let par = codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_H264 else {
            throw VideoDecoderError.unsupportedCodec(id: par.codec_id.rawValue)
        }
        guard par.format == AV_PIX_FMT_YUV420P.rawValue || par.format == AV_PIX_FMT_YUVJ420P.rawValue else {
            let name = av_get_pix_fmt_name(AVPixelFormat(rawValue: par.format)).map { String(cString: $0) } ?? "\(par.format)"
            throw VideoDecoderError.unsupportedConfiguration(codec: "H.264 MVC", detail: "pixel format \(name)")
        }
        guard par.field_order == AV_FIELD_PROGRESSIVE || par.field_order == AV_FIELD_UNKNOWN else {
            throw VideoDecoderError.unsupportedConfiguration(codec: "H.264 MVC", detail: "interlaced")
        }

        var settings = Edge264MvcSettings()
        edge264mvc_default_settings(&settings)
        settings.n_threads = Self.threadCount(activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount)
        var opened: OpaquePointer?
        let ret = edge264mvc_open(&opened, &settings)
        guard Int(ret) == EDGE264MVC_OK, let opened, let frame = av_frame_alloc() else {
            edge264mvc_close(&opened)
            throw VideoDecoderError.sessionCreationFailed(status: OSStatus(ret))
        }

        var sets = MVCParameterSets()
        if let extradata = par.extradata, par.extradata_size > 0 {
            let bytes = Array(UnsafeBufferPointer(start: extradata, count: Int(par.extradata_size)))
            for nal in MVCParameterSets.configurationRecordNALs(bytes) ?? VideoConfigRecord.splitAnnexBNALs(bytes) {
                sets.observe(nal)
            }
        }
        if let record = mvcConfigurationRecord {
            MVCParameterSets.configurationRecordNALs(record)?.forEach { sets.observe($0) }
        }

        let color = ColorDescription(codecpar: codecpar)
        let tags = ColorAttachments.presented(color)
        var attachments: [CFString: Any] = [
            kCVImageBufferColorPrimariesKey: tags.primaries,
            kCVImageBufferTransferFunctionKey: tags.transfer,
            kCVImageBufferYCbCrMatrixKey: tags.matrix,
        ]
        if let chroma = SoftwareVideoDecoder.chromaLocationTag(par.chroma_location) {
            attachments[kCVImageBufferChromaLocationTopFieldKey] = chroma
            attachments[kCVImageBufferChromaLocationBottomFieldKey] = chroma
        }
        let streamSAR = SoftwareVideoDecoder.declaredStreamSAR(
            bitstream: par.sample_aspect_ratio, container: stream.pointee.sample_aspect_ratio)
        if let sar = SoftwareVideoDecoder.resolveSAR(
            frame: AVRational(num: 0, den: 1), codecCtx: AVRational(num: 0, den: 1), stream: streamSAR,
            width: par.width, height: par.height) {
            attachments[kCVImageBufferPixelAspectRatioKey] = [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(sar.num),
                kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(sar.den),
            ] as NSDictionary
        }
        let output = SoftwareVideoDecoder.OutputFormat(tenBit: false, fullRange: par.color_range == AVCOL_RANGE_JPEG)

        lock.lock()
        decoder = opened
        planeFrame = frame
        frame.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        self.onFrame = onFrame
        framing = A53SEIParser.nalFraming(codec: .h264, extradata: par.extradata, size: Int(par.extradata_size))
        timeBase = stream.pointee.time_base
        parameterSets = sets
        needsParameterSets = !sets.isEmpty
        outputFormat = output
        self.attachments = attachments
        decodedFormat = DecodedVideoFormat(
            frame: VideoStreamFormat(pixelFormat: AVPixelFormat(rawValue: par.format), declaredBitDepth: 8,
                                     color: color, codecID: AV_CODEC_ID_H264, profile: par.profile),
            pixelBufferFormat: DecodedVideoFormat.fourCC(output.pixelFormatType))
        reportedFormat = false
        firedFirstDependentView = false
        lock.unlock()

        EngineLog.emit(
            "[SWDecoder] Opened H.264 MVC: \(par.width)x\(par.height), edge264 \(String(cString: edge264mvc_version())), "
            + "threads=\(settings.n_threads), parameter sets from records: \(sets.replay.count)"
            + (mvcConfigurationRecord != nil ? " (mvcC declared)" : ""),
            category: .swPlayback)
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        // AE#492: a packet decided on before a flush must not be sent after it.
        if let epoch, epoch != _feedEpoch { return }
        guard decoder != nil, let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        if needsParameterSets {
            needsParameterSets = false
            for nal in parameterSets.replay {
                nal.withUnsafeBufferPointer { send($0, pts: pts) }
            }
        }
        A53SEIParser.forEachNAL(UnsafePointer(data), Int(packet.pointee.size), framing) { nal, size in
            let buffer = UnsafeBufferPointer(start: nal, count: size)
            parameterSets.observe(buffer)
            send(buffer, pts: pts)
        }
        receiveFrames()
    }

    func flush() {
        lock.lock()
        defer { lock.unlock() }
        _feedEpoch &+= 1
        if let decoder { edge264mvc_flush(decoder) }
        needsParameterSets = true
    }

    /// edge264 holds back the pictures its workers are still on; `send_end` hands them over.
    func drainForEndOfStream() {
        lock.lock()
        defer { lock.unlock() }
        guard let decoder, Int(edge264mvc_send_end(decoder)) == EDGE264MVC_OK else { return }
        receiveFrames()
        // A NAL after the end starts a new stream, without the sets of the old one.
        needsParameterSets = true
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        edge264mvc_close(&decoder)
        if swsContext != nil {
            sws_freeContext(swsContext)
            swsContext = nil
        }
        av_frame_free(&planeFrame)
        basePool = nil
        dependentPool = nil
        poolWidth = 0
        poolHeight = 0
        onFrame = nil
    }

    // MARK: - Under `lock`

    private func send(_ nal: UnsafeBufferPointer<UInt8>, pts: Int64) {
        guard let decoder, let base = nal.baseAddress, !nal.isEmpty else { return }
        for _ in 0..<Self.maxSendRounds {
            let ret = Int(edge264mvc_send_nal(decoder, base, nal.count, pts, 0))
            guard ret == EDGE264MVC_AGAIN else {
                // UNSUPPORTED covers the unspecified NAL types some Blu-ray remuxes keep; CORRUPT conceals.
                if ret != EDGE264MVC_OK { logSendResult(ret, nalType: base[0] & 0x1F) }
                return
            }
            receiveFrames()
        }
        logSendResult(EDGE264MVC_AGAIN, nalType: base[0] & 0x1F)
    }

    private func logSendResult(_ ret: Int, nalType: UInt8) {
        guard loggedSendResults.insert(ret).inserted else { return }
        EngineLog.emit("[SWDecoder] edge264 send_nal returned \(ret) for NAL type \(nalType); skipped (logged once per result)",
                       category: .swPlayback)
    }

    private func receiveFrames() {
        guard let decoder else { return }
        var frame = Edge264MvcFrame()
        while Int(edge264mvc_receive_frame(decoder, &frame)) == EDGE264MVC_OK {
            autoreleasepool { emit(frame) }
            edge264mvc_release_frame(decoder, &frame)
        }
    }

    private func emit(_ frame: Edge264MvcFrame) {
        skipLock.lock()
        _framesDecoded &+= 1
        skipLock.unlock()
        let base = frame.views.0
        guard base.planes.0 != nil else { return }
        let pts = SourceTimestampBounds.cmTime(ticks: base.pts, timeBase: timeBase)
        if let threshold = skipUntilPTS, pts.isValid {
            if CMTimeCompare(pts, threshold) < 0 { return }
            clearSkip(ifStillAt: threshold)
        }
        guard frame.bit_depth_Y == 8, frame.bit_depth_C == 8,
              frame.width_C == (frame.width_Y + 1) / 2, frame.height_C == (frame.height_Y + 1) / 2 else {
            if !loggedUnsupportedFrame {
                loggedUnsupportedFrame = true
                EngineLog.emit("[SWDecoder] edge264 frame not 8-bit 4:2:0 (\(frame.bit_depth_Y)-bit, "
                               + "\(frame.width_Y)x\(frame.height_Y) luma, \(frame.width_C)x\(frame.height_C) chroma); dropped",
                               category: .swPlayback)
            }
            return
        }
        guard preparePools(width: frame.width_Y, height: frame.height_Y),
              let basePool, let dependentPool,
              let baseBuffer = convert(base, of: frame, into: basePool) else { return }
        let dependent = frame.views.1
        let dependentBuffer = dependent.planes.0 == nil ? nil : convert(dependent, of: frame, into: dependentPool)
        // Before delivery: a renderer handed the base buffer finds its entry, or none for this picture.
        dependentViews.store(dependentBuffer, forBase: baseBuffer)
        if dependentBuffer != nil, !firedFirstDependentView {
            firedFirstDependentView = true
            onFirstDependentView?()
        }
        if !reportedFormat, let decodedFormat, let onDecodedFormat {
            reportedFormat = true
            onDecodedFormat(decodedFormat)
        }
        onFrame?(baseBuffer, pts, nil)
    }

    private func clearSkip(ifStillAt threshold: CMTime) {
        skipLock.lock()
        if let current = _skipUntilPTS, CMTimeCompare(current, threshold) == 0 {
            _skipUntilPTS = nil
        }
        skipLock.unlock()
    }

    private func preparePools(width: Int32, height: Int32) -> Bool {
        guard let planeFrame, width > 0, height > 0 else { return false }
        if basePool == nil || dependentPool == nil || width != poolWidth || height != poolHeight {
            let type = outputFormat.pixelFormatType
            basePool = SoftwareVideoDecoder.makePixelBufferPool(width: Int(width), height: Int(height), pixelFormatType: type)
            dependentPool = SoftwareVideoDecoder.makePixelBufferPool(width: Int(width), height: Int(height), pixelFormatType: type)
            poolWidth = width
            poolHeight = height
            planeFrame.pointee.width = width
            planeFrame.pointee.height = height
        }
        swsContext = sws_getCachedContext(
            swsContext, width, height, AV_PIX_FMT_YUV420P, width, height, outputFormat.swscaleFormat,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil)
        return swsContext != nil
    }

    private func convert(_ view: Edge264MvcView, of frame: Edge264MvcFrame, into pool: CVPixelBufferPool) -> CVPixelBuffer? {
        guard let planeFrame, let swsContext else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let buffer = out else { return nil }
        planeFrame.pointee.data.0 = UnsafeMutablePointer(mutating: view.planes.0)
        planeFrame.pointee.data.1 = UnsafeMutablePointer(mutating: view.planes.1)
        planeFrame.pointee.data.2 = UnsafeMutablePointer(mutating: view.planes.2)
        planeFrame.pointee.linesize.0 = frame.stride_Y
        planeFrame.pointee.linesize.1 = frame.stride_C
        planeFrame.pointee.linesize.2 = frame.stride_C
        SoftwareVideoDecoder.scale(planeFrame, into: buffer, with: swsContext)
        CVBufferSetAttachments(buffer, attachments as CFDictionary, .shouldPropagate)
        return buffer
    }
}
#endif
