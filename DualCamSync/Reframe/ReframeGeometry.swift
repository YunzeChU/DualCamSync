import CoreGraphics
import Foundation

/// The canvas follows A's display orientation throughout the edit. A cut
/// changes roles, never the aspect ratio or which clip supplies the sound.
struct ReframeEdit: Equatable {
    var primarySlot: CameraSlot = .a
    var center = PiPComposition.default.center
    var widthFraction = PiPComposition.default.widthFraction
    /// Seconds. Positive skips B's leader; negative skips A's leader.
    var offsetB: Double = 0
    var switchTimes: [Double] = []

    func pipRect(in canvas: CGSize) -> CGRect {
        guard canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0,
              canvas.height > 0 else { return .zero }
        let width = min(PiPComposition.maximumWidthFraction, max(PiPComposition.minimumWidthFraction,
            widthFraction.isFinite ? widthFraction : PiPComposition.default.widthFraction))
        // Normalized inset, so the control surface and the exported video
        // agree even when their pixel dimensions differ by a large factor.
        let bound = width / 2 + 0.015
        let x = min(1 - bound, max(bound, center.x.isFinite ? center.x : 0.5))
        let y = min(1 - bound, max(bound, center.y.isFinite ? center.y : 0.5))
        return CGRect(x: (x - width / 2) * canvas.width, y: (y - width / 2) * canvas.height,
                      width: width * canvas.width, height: width * canvas.height)
    }

    func normalizedSwitchTimes(duration: Double, frameDuration: Double) -> [Double] {
        guard duration.isFinite, frameDuration.isFinite, frameDuration > 0,
              duration > frameDuration else { return [] }
        var indices = Set<Double>()
        for time in switchTimes where time.isFinite && time > 0 && time < duration {
            let frame = (time / frameDuration).rounded()
            guard frame > 0, frame * frameDuration < duration - 0.000001 else { continue }
            indices.insert(frame)
        }
        return indices.sorted().map { $0 * frameDuration }
    }
}

enum ReframeError: LocalizedError {
    case unreadable(String)
    case orientation
    case noOverlap
    case hdr
    case destination
    case export
    case incomplete

    var errorDescription: String? {
        switch self {
        case .unreadable(let label): return "\(label) 路缺少可读取的连续视频，请重新选择原片。"
        case .orientation: return "无法还原这段视频的画幅或方向，请选择未旋转裁切的原片。"
        case .noOverlap: return "校时后两段视频没有足够的共同画面，请减小偏移。"
        case .hdr: return "当前素材或设备无法确保保留 HDR，请换用兼容的原片。"
        case .destination: return "请为合成片选择新的 MP4 文件，已有文件不会被覆盖。"
        case .export: return "当前设备无法按此画幅导出，请检查素材与剩余空间。"
        case .incomplete: return "合成片的画面或声音不完整，原片仍保留。"
        }
    }
}

/// The default AVFoundation compositor crops in source coordinates, then
/// applies the transform. Both are derived from one aspect-fill mapping.
struct ReframeGeometry {
    let source: CGRect
    let preferred: CGAffineTransform
    let oriented: CGRect

    // Keep both the encoded and display raster within DCI 8K bounds. A
    // finite but huge track matrix must not reach the renderer or Int casts.
    private static func validSize(_ size: CGSize) -> Bool {
        (2...8192).contains(size.width) && (2...8192).contains(size.height)
            && size.width * size.height <= 8192 * 4320
    }

    init(size: CGSize, transform: CGAffineTransform) throws {
        guard Self.validSize(size),
              [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
                .allSatisfy({ $0.isFinite && abs($0) <= 16_384 }),
              abs(transform.a * transform.d - transform.b * transform.c) > 0.000001 else {
            throw ReframeError.orientation
        }
        // Arbitrary rotations would require a non-rectangular crop to avoid
        // leaking the inset outside its border. Camera rotations and flips fit.
        guard (abs(transform.b) < 0.00001 && abs(transform.c) < 0.00001)
                || (abs(transform.a) < 0.00001 && abs(transform.d) < 0.00001) else {
            throw ReframeError.orientation
        }
        let native = CGRect(origin: .zero, size: size)
        let upright = native.applying(transform).standardized
        guard Self.validSize(upright.size), upright.minX.isFinite, upright.minY.isFinite else {
            throw ReframeError.orientation
        }
        source = native
        preferred = transform
        oriented = upright
    }

    func placement(in rect: CGRect) -> (transform: CGAffineTransform, crop: CGRect) {
        let scale = max(rect.width / oriented.width, rect.height / oriented.height)
        let fill = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                     tx: rect.midX - scale * oriented.midX,
                                     ty: rect.midY - scale * oriented.midY)
        let mapping = preferred.concatenating(fill)
        let crop = rect.applying(mapping.inverted()).standardized.intersection(source)
        return (mapping, crop)
    }
}
