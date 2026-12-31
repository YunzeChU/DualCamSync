import CoreGraphics
import Foundation

/// 预览与合成共用相同的形状、边框和不透明度。默认值保持原有取景效果。
struct PiPAppearance: Codable, Equatable {
    enum Form: String, CaseIterable, Codable {
        case rounded, rectangle, square, circle

        var title: String {
            switch self {
            case .rounded: return "圆角"
            case .rectangle: return "矩形"
            case .square: return "方形"
            case .circle: return "圆形"
            }
        }

        var equalSides: Bool { self == .circle || self == .square }
    }

    enum Border: String, CaseIterable, Codable {
        case none, fine, medium, bold

        var title: String {
            switch self {
            case .none: return "无"
            case .fine: return "细"
            case .medium: return "中"
            case .bold: return "粗"
            }
        }

        func width(in size: CGSize) -> CGFloat {
            let short = min(size.width, size.height)
            switch self {
            case .none: return 0
            case .fine: return short * 0.015
            case .medium: return short * 0.03
            case .bold: return short * 0.05
            }
        }
    }

    enum Tint: String, CaseIterable, Codable {
        case white, black, gold, blue

        var title: String {
            switch self {
            case .white: return "白色"
            case .black: return "黑色"
            case .gold: return "金色"
            case .blue: return "蓝色"
            }
        }

        var rgb: (r: CGFloat, g: CGFloat, b: CGFloat) {
            switch self {
            case .white: return (1, 1, 1)
            case .black: return (0, 0, 0)
            case .gold: return (1, 0.82, 0.22)
            case .blue: return (0.18, 0.69, 1)
            }
        }
    }

    var form: Form = .rounded
    var border: Border = .none
    var tint: Tint = .white
    var opacity: Double = 1
    var snapToEdges = false

    var isValid: Bool { opacity.isFinite && (0.2...1).contains(opacity) }
}

extension PiPComposition {
    func cornerRadius(for size: CGSize) -> CGFloat {
        let maximum = min(size.width, size.height) / 2
        switch appearance.form {
        case .circle: return maximum
        case .rounded: return min(maximum, size.width * cornerRadiusFraction)
        case .rectangle, .square: return 0
        }
    }
}

extension PiPFraming {
    /// 手指抬起才吸附。捏合只改变大小，轻点交换不会移动小窗。
    func snappedAfterPan(in canvas: CGSize) -> PiPFraming {
        guard composition.appearance.snapToEdges, canvas.width > 0, canvas.height > 0 else { return self }
        var next = clamped(in: canvas)
        let rect = next.composition.rect(in: canvas)
        let inset = PiPComposition.edgeInset
        let threshold: CGFloat = 16
        func snap(_ low: CGFloat, _ high: CGFloat, _ span: CGFloat, _ position: CGFloat) -> CGFloat {
            if low - inset <= threshold { return (inset + (high - low) / 2) / span }
            if span - high - inset <= threshold { return 1 - (inset + (high - low) / 2) / span }
            return position
        }
        next.composition.center = CGPoint(
            x: snap(rect.minX, rect.maxX, canvas.width, next.composition.center.x),
            y: snap(rect.minY, rect.maxY, canvas.height, next.composition.center.y))
        return next.clamped(in: canvas)
    }
}
