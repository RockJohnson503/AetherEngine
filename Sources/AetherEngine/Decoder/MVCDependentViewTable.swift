import Foundation
import CoreVideo
import IOSurface

/// The dependent (second-eye) view of each H.264 MVC picture, keyed by the IOSurface of the base
/// view it was decoded with. The base view travels the normal video path; a renderer that wants both
/// eyes asks for the dependent view of the base buffer it is about to draw.
///
/// Keyed by surface rather than carried as a buffer attachment because the display path copies
/// attachments selectively; a lookup that misses costs a 2D frame, never a mismatched eye.
final class MVCDependentViewTable: @unchecked Sendable {
    /// Well above the frames the display path holds at once (a pool cycles a few dozen surfaces);
    /// what a decoder that stopped mid-stream leaves behind is dropped as a whole.
    static let maxEntries = 64

    private let lock = NSLock()
    private var dependents: [IOSurfaceID: CVPixelBuffer] = [:]

    /// Before the base view is delivered, so a renderer never sees a base buffer without its entry.
    /// A nil `dependent` removes the entry, so a recycled base surface never pairs with a stale eye.
    func store(_ dependent: CVPixelBuffer?, forBase base: CVPixelBuffer) {
        guard let key = Self.surfaceID(of: base) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let dependent {
            if dependents[key] == nil, dependents.count >= Self.maxEntries {
                dependents.removeAll(keepingCapacity: true)
            }
            dependents[key] = dependent
        } else {
            dependents.removeValue(forKey: key)
        }
    }

    func dependentView(for base: CVPixelBuffer) -> CVPixelBuffer? {
        guard let key = Self.surfaceID(of: base) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return dependents[key]
    }

    func removeAll() {
        lock.lock()
        dependents.removeAll()
        lock.unlock()
    }

    private static func surfaceID(of buffer: CVPixelBuffer) -> IOSurfaceID? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        return IOSurfaceGetID(surface)
    }
}
