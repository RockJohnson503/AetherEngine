import Foundation

/// The H.264 parameter sets an MVC decode needs: the base view's SPS and PPS, the dependent view's
/// subset SPS and PPS. They come from the configuration records (the track's avcC, Matroska's mvcC)
/// and from the stream itself. A decoder flush discards them with the pictures, and a seek then lands
/// on an IDR whose sets went by long before, so the decoder is handed `replay` again first.
struct MVCParameterSets {

    private var sequences: [Int: [UInt8]] = [:]
    private var subsetSequences: [Int: [UInt8]] = [:]
    private var pictures: [Int: [UInt8]] = [:]

    var isEmpty: Bool { sequences.isEmpty && subsetSequences.isEmpty && pictures.isEmpty }

    /// Every set held, in an order a decoder accepts: each SPS and subset SPS before the PPS that
    /// refer to them.
    var replay: [[UInt8]] {
        [sequences, subsetSequences, pictures].flatMap { sets in sets.keys.sorted().compactMap { sets[$0] } }
    }

    /// Keeps `nal` when it is a parameter set (NAL type 7, 8 or 15), in place of an earlier one with
    /// the same id. Anything else, or a set whose id does not parse, is left alone.
    mutating func observe(_ nal: UnsafeBufferPointer<UInt8>) {
        guard let header = nal.first else { return }
        switch header & 0x1F {
        case 7:
            if let id = Self.sequenceID(nal) { sequences[id] = Array(nal) }
        case 15:
            // A subset SPS opens with the same seq_parameter_set_data as an SPS.
            if let id = Self.sequenceID(nal) { subsetSequences[id] = Array(nal) }
        case 8:
            if let id = Self.pictureID(nal) { pictures[id] = Array(nal) }
        default:
            break
        }
    }

    mutating func observe(_ nal: [UInt8]) {
        nal.withUnsafeBufferPointer { observe($0) }
    }

    /// The NAL units of an avcC or mvcC record, which share their syntax (ISO/IEC 14496-15 5.3.3.1 and
    /// 8.3.3.1; an mvcC's sequence list holds subset SPS). Nil when `record` is not one.
    static func configurationRecordNALs(_ record: [UInt8]) -> [[UInt8]]? {
        guard record.count >= 7, record[0] == 1 else { return nil }
        var cursor = 5
        var nals: [[UInt8]] = []
        func readSet() -> [UInt8]? {
            guard cursor + 2 <= record.count else { return nil }
            let size = Int(record[cursor]) << 8 | Int(record[cursor + 1])
            cursor += 2
            guard size > 0, size <= record.count - cursor else { return nil }
            defer { cursor += size }
            return Array(record[cursor..<(cursor + size)])
        }
        let sequenceCount = Int(record[cursor] & 0x1F)
        cursor += 1
        for _ in 0..<sequenceCount {
            guard let nal = readSet() else { return nil }
            nals.append(nal)
        }
        guard cursor < record.count else { return nil }
        let pictureCount = Int(record[cursor])
        cursor += 1
        for _ in 0..<pictureCount {
            guard let nal = readSet() else { return nil }
            nals.append(nal)
        }
        return nals
    }

    private static func sequenceID(_ nal: UnsafeBufferPointer<UInt8>) -> Int? {
        guard nal.count >= 5 else { return nil }
        var reader = H264SPS.BitReader(H264SPS.unescape(Array(nal.dropFirst())))
        // profile_idc, the constraint flags and level_idc come first.
        guard reader.u(24) != nil, let id = reader.ue(), id < 32 else { return nil }
        return id
    }

    private static func pictureID(_ nal: UnsafeBufferPointer<UInt8>) -> Int? {
        guard nal.count >= 2 else { return nil }
        var reader = H264SPS.BitReader(H264SPS.unescape(Array(nal.dropFirst())))
        guard let id = reader.ue(), id < 256 else { return nil }
        return id
    }
}
