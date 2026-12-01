import Foundation
import Testing
@testable import AetherEngine

/// edge264 discards the parameter sets with the pictures on a flush, and a seek lands on an IDR whose
/// sets went by long before. `MVCParameterSets` keeps every set the decode met (the avcC, the mvcC, the
/// stream) and replays them after the flush, each SPS and subset SPS ahead of the PPS that refers to it.
@Suite("The parameter sets an MVC decode needs are kept and replayed")
struct MVCParameterSetReplayTests {

    // A NAL header, then just enough of the syntax to carry the id.
    static let sps0: [UInt8] = [0x67, 0x64, 0x00, 0x28, 0x80]
    static let sps0Level41: [UInt8] = [0x67, 0x64, 0x00, 0x29, 0x80]
    static let sps1: [UInt8] = [0x67, 0x64, 0x00, 0x28, 0x40]
    static let subsetSPS1: [UInt8] = [0x6F, 0x76, 0x00, 0x28, 0x40]
    static let pps0: [UInt8] = [0x68, 0xCE]
    static let pps1: [UInt8] = [0x68, 0x48]

    @Test("avcC and mvcC records give up their sets; a record that is not one gives none")
    func configurationRecords() {
        let avcC: [UInt8] = [0x01, 0x64, 0x00, 0x28, 0xFF, 0xE1, 0x00, 0x05] + Self.sps0 + [0x01, 0x00, 0x02] + Self.pps0
        #expect(MVCParameterSets.configurationRecordNALs(avcC) == [Self.sps0, Self.pps0])
        // A High profile avcC ends with its chroma and bit depth fields, which are not sets.
        #expect(MVCParameterSets.configurationRecordNALs(avcC + [0xFD, 0xF8, 0xF8, 0x00]) == [Self.sps0, Self.pps0])
        let mvcC: [UInt8] = [0x01, 0x76, 0x00, 0x28, 0xFF, 0xE1, 0x00, 0x05] + Self.subsetSPS1
            + [0x01, 0x00, 0x02] + Self.pps1
        #expect(MVCParameterSets.configurationRecordNALs(mvcC) == [Self.subsetSPS1, Self.pps1])

        #expect(MVCParameterSets.configurationRecordNALs([0x00, 0x00, 0x00, 0x01] + Self.sps0) == nil, "Annex B")
        #expect(MVCParameterSets.configurationRecordNALs(Array(avcC.dropLast())) == nil, "a set past the end")
        #expect(MVCParameterSets.configurationRecordNALs(Array(avcC.prefix(13))) == nil, "no PPS count")
    }

    @Test("a later set with the same id replaces the earlier one, and the replay puts every SPS first")
    func replayOrder() {
        var sets = MVCParameterSets()
        #expect(sets.isEmpty)
        let idrSlice: [UInt8] = [0x65, 0x88, 0x84]
        let sliceExtension: [UInt8] = [0x74, 0x00, 0x00]
        for nal in [Self.pps1, Self.subsetSPS1, Self.pps0, Self.sps1, Self.sps0, idrSlice, sliceExtension, Self.sps0Level41] {
            sets.observe(nal)
        }
        #expect(!sets.isEmpty)
        #expect(sets.replay == [Self.sps0Level41, Self.sps1, Self.subsetSPS1, Self.pps0, Self.pps1])
    }

    @Test("a set whose id does not parse is left out")
    func unparsableSetsAreLeftOut() {
        var sets = MVCParameterSets()
        sets.observe([UInt8]())
        sets.observe([0x67, 0x64, 0x00])
        sets.observe([0x68])
        // seq_parameter_set_id 32 is past the 0...31 the syntax allows.
        sets.observe([0x67, 0x64, 0x00, 0x28, 0x04, 0x20])
        #expect(sets.isEmpty)
    }
}
