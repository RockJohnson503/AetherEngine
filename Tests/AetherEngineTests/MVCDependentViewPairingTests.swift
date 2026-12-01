import Foundation
import CoreVideo
import IOSurface
import Testing
@testable import AetherEngine

/// `MVCVideoDecoder` stores each dependent view in `MVCDependentViewTable` under the IOSurface of the base
/// buffer it was decoded with, where `AetherEngine.mvcDependentView(for:)` finds it for the picture the
/// layer shows.
@Suite("An MVC dependent view is paired with the base view it was decoded with")
struct MVCDependentViewPairingTests {

    private static func buffer(onSurface: Bool = true) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attributes = onSurface ? [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary : nil
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    attributes, &out) == kCVReturnSuccess)
        return try #require(out)
    }

    @Test("the view stored for a base buffer is read back for that buffer only, and nil removes it")
    func pairsByBase() throws {
        let table = MVCDependentViewTable()
        let base = try Self.buffer(), other = try Self.buffer(), dependent = try Self.buffer()
        table.store(dependent, forBase: base)
        #expect(table.dependentView(for: base) === dependent)
        #expect(table.dependentView(for: other) == nil)
        // A recycled base surface whose new picture came without a dependent view.
        table.store(nil, forBase: base)
        #expect(table.dependentView(for: base) == nil)
    }

    /// The display layer may hand back its own buffer object for the surface it shows.
    @Test("another buffer over the same surface finds the same view")
    func pairsBySurface() throws {
        let table = MVCDependentViewTable()
        let base = try Self.buffer(), dependent = try Self.buffer()
        table.store(dependent, forBase: base)
        let surface = try #require(CVPixelBufferGetIOSurface(base)?.takeUnretainedValue())
        var wrapped: Unmanaged<CVPixelBuffer>?
        #expect(CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &wrapped) == kCVReturnSuccess)
        let rewrapped = try #require(wrapped?.takeRetainedValue())
        #expect(rewrapped !== base)
        #expect(table.dependentView(for: rewrapped) === dependent)
    }

    @Test("a base buffer without a surface is never paired")
    func noSurfaceNoPair() throws {
        let table = MVCDependentViewTable()
        let base = try Self.buffer(onSurface: false)
        table.store(try Self.buffer(), forBase: base)
        #expect(table.dependentView(for: base) == nil)
    }

    @Test("the table stays bounded, and is emptied on demand")
    func staysBounded() throws {
        let table = MVCDependentViewTable()
        let dependent = try Self.buffer()
        let bases = try (0...MVCDependentViewTable.maxEntries).map { _ in try Self.buffer() }
        for base in bases { table.store(dependent, forBase: base) }
        #expect(table.dependentView(for: bases[0]) == nil, "dropped when the table filled")
        #expect(table.dependentView(for: bases[bases.count - 1]) === dependent)
        // Storing over an entry already held never empties the table.
        table.store(dependent, forBase: bases[bases.count - 1])
        #expect(table.dependentView(for: bases[bases.count - 1]) === dependent)
        table.removeAll()
        #expect(table.dependentView(for: bases[bases.count - 1]) == nil)
    }
}
