import AVFoundation
import Foundation

/// 录制分辨率/帧率档位（全局统一，两路摄像头同规格）
/// 注：4K60 档已移除——AVCaptureMultiCamSession 双路同时 4K60 会超出
/// 多摄会话带宽限制（Apple 官方能力矩阵不支持），实测不可用。
enum ResolutionPreset: String, CaseIterable, Identifiable {
    case uhd30 = "4K30"
    case hd60  = "1080P60"
    case hd30  = "1080P30"

    var id: String { rawValue }

    /// 分辨率部分（不含帧率，帧率单独显示，避免 "1080P30" + "30 FPS" 重复）
    var displayName: String {
        switch self {
        case .uhd30: return "4K"
        case .hd60, .hd30: return "1080P"
        }
    }

    /// 帧率文本（英文 FPS 写法）
    var frameRateText: String {
        switch self {
        case .uhd30, .hd30: return "30 FPS"
        case .hd60: return "60 FPS"
        }
    }

    /// 目标帧率
    var fps: Int {
        switch self {
        case .uhd30: return 30
        case .hd60:  return 60
        case .hd30:  return 30
        }
    }

    /// 横屏（自然方向）下的基础分辨率，宽×高
    var landscapeDimensions: (width: Int32, height: Int32) {
        switch self {
        case .uhd30: return (3840, 2160)
        case .hd60, .hd30: return (1920, 1080)
        }
    }
}

/// 预览布局：上下/左右等分双屏 或 画中画
enum PreviewLayout: String, CaseIterable, Identifiable {
    case split            // 等分双屏
    case pictureInPicture // 画中画

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .split:            return "分屏"
        case .pictureInPicture: return "画中画"
        }
    }
    /// 设置面板/切换按钮用图标
    var systemImage: String {
        switch self {
        case .split:            return "rectangle.split.2x1"
        case .pictureInPicture: return "rectangle.inset.bottomright.filled"
        }
    }
}

/// 录制输出模式
enum RecordingMode: String, CaseIterable, Identifiable {
    case composite = "合成单条"  // 模式A：两路合成为一条 MP4（构图跟随预览布局）
    case dualFiles = "双独立文件" // 模式B：输出两条独立 MP4，同源时间戳对齐

    var id: String { rawValue }
    var displayName: String { rawValue }

    /// 模式说明（设置面板副标题）
    var detail: String {
        switch self {
        case .composite: return "两路画面实时合成为一条视频，带立体声音轨"
        case .dualFiles: return "两路各存一条 MP4，时间线同源对齐；支持空间音频"
        }
    }
}

/// 摄像头插槽（A 路 / B 路）
enum CameraSlot: String, CaseIterable, Identifiable {
    case a = "A"
    case b = "B"

    var id: String { rawValue }

    /// 与数组下标对应：0 = A，1 = B
    var index: Int {
        switch self {
        case .a: return 0
        case .b: return 1
        }
    }

    var displayName: String { rawValue }
}

/// 画中画构图的单一归一化来源。中心点相对预览/成片画布（y 从顶部算），
/// 宽度相对画布宽；高度按各自画布的视频比例推导，因此横竖屏、预览与成片
/// 都使用同一份位置、尺寸和圆角语义，而不依赖屏幕 pt 偏移。
struct PiPComposition: Equatable {
    static let minimumWidthFraction: CGFloat = 0.18
    static let maximumWidthFraction: CGFloat = 0.42
    static let edgeInset: CGFloat = 8

    var center: CGPoint
    var widthFraction: CGFloat
    var cornerRadiusFraction: CGFloat

    static let `default` = PiPComposition(center: CGPoint(x: 0.22, y: 0.20),
                                          widthFraction: 0.26,
                                          cornerRadiusFraction: 18 / 101)

    func size(in canvas: CGSize, videoHeightOverWidth: CGFloat) -> CGSize {
        let width = canvas.width * widthFraction
        return CGSize(width: width, height: width * videoHeightOverWidth)
    }

    func clamped(in canvas: CGSize, videoHeightOverWidth: CGFloat) -> PiPComposition {
        guard canvas.width > 0, canvas.height > 0 else { return self }
        let width = min(max(widthFraction, Self.minimumWidthFraction), Self.maximumWidthFraction)
        let window = CGSize(width: canvas.width * width,
                            height: canvas.width * width * videoHeightOverWidth)
        let minX = (window.width / 2 + Self.edgeInset) / canvas.width
        let maxX = 1 - minX
        let minY = (window.height / 2 + Self.edgeInset) / canvas.height
        let maxY = 1 - minY
        return PiPComposition(center: CGPoint(x: min(max(center.x, minX), maxX),
                                             y: min(max(center.y, minY), maxY)),
                              widthFraction: width,
                              cornerRadiusFraction: cornerRadiusFraction)
    }
}

/// PiP 手势的纯触摸归属状态。两指一旦进入缩放，直到所有手指离开都不会
/// 回退为单指拖动或轻点，避免 pinch 结束时遗留 pan/tap 回调。
struct PiPTouchOwnership: Equatable {
    enum Operation: Equatable { case pending, pan, scale }
    private(set) var operation: Operation = .pending

    mutating func update(touchCount: Int, translationMagnitude: CGFloat) -> Operation {
        if touchCount >= 2 { operation = .scale }
        else if operation == .pending && translationMagnitude >= 12 { operation = .pan }
        return operation
    }

    mutating func finishIfAllTouchesEnded(_ touchCount: Int) -> Operation? {
        guard touchCount == 0 else { return nil }
        let finished = operation
        operation = .pending
        return finished
    }
}

// MARK: - 降级选择纯函数（CameraManager.ensurePresetSupported 的纯逻辑封装）
// 语义与生产内联逻辑一致：按声明顺序（4K30 → 1080P60 → 1080P30，从高到低）
// 取第一个 supports 判定为 true 的档位；全部不可用时返回 nil（保持原档位）。
extension ResolutionPreset {
    static func bestAvailablePreset(supports: (ResolutionPreset) -> Bool) -> ResolutionPreset? {
        allCases.first(where: supports)
    }
}
