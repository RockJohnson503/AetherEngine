import AetherLibavcodec
import AetherLibavutil

/// The projection the source video declares: `AetherEngine.sourceVideoProjection`. The engine presents
/// every source flat; a host that maps 180° or 360° video onto a sphere reads this instead of guessing
/// from the file name.
public enum VideoProjection: Sendable, Equatable {
    /// The whole sphere, equirectangular (360°).
    case equirectangular
    /// The front half of the sphere, equirectangular (180°): APMP `hequ`, or an equirectangular tile
    /// that keeps the middle half of the width and the full height (VR180).
    case halfEquirectangular
    /// A cube map, a fisheye, Apple's parametric immersive, a flat (rectilinear) picture, or another
    /// part of an equirectangular sphere.
    case other
}

extension VideoProjection {

    /// The declaration in a stream's spherical side data (`AV_PKT_DATA_SPHERICAL`: an MP4's `sv3d`,
    /// APMP's `vexu { proj }`, Matroska `Projection`), nil when there is none.
    static func container(_ codecpar: UnsafePointer<AVCodecParameters>) -> VideoProjection? {
        guard let item = av_packet_side_data_get(codecpar.pointee.coded_side_data,
                                                 codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_SPHERICAL),
              let raw = item.pointee.data, item.pointee.size >= MemoryLayout<AVSphericalMapping>.size
        else { return nil }
        let mapping = raw.withMemoryRebound(to: AVSphericalMapping.self, capacity: 1) { $0.pointee }
        return resolve(mapping.projection, bounds: (mapping.bound_left, mapping.bound_top,
                                                    mapping.bound_right, mapping.bound_bottom))
    }

    /// How far each side bound of a VR180 tile may stray from a quarter of the width, as a fraction of it.
    /// Writers do not always split the left-out half evenly: a VR180 WebM declares 1921 and 1919 of 7680 pixels.
    static let frontHalfBoundTolerance = 0.01

    /// `bounds` (left, top, right, bottom) are how much of the whole sphere's width or height the tile
    /// leaves out on each side, 0.32 fixed point; only an equirectangular tile has them.
    static func resolve(
        _ projection: AVSphericalProjection,
        bounds: (left: UInt32, top: UInt32, right: UInt32, bottom: UInt32)
    ) -> VideoProjection {
        switch projection {
        case AV_SPHERICAL_EQUIRECTANGULAR: return .equirectangular
        case AV_SPHERICAL_HALF_EQUIRECTANGULAR: return .halfEquirectangular
        case AV_SPHERICAL_EQUIRECTANGULAR_TILE:
            // VR180 leaves out a quarter on the left and on the right.
            func isQuarter(_ bound: UInt32) -> Bool {
                abs(Double(bound) / 0x1_0000_0000 - 0.25) <= frontHalfBoundTolerance
            }
            let isFrontHalf = isQuarter(bounds.left) && isQuarter(bounds.right) && bounds.top == 0 && bounds.bottom == 0
            return isFrontHalf ? .halfEquirectangular : .other
        default: return .other
        }
    }
}
