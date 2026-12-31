import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

/// 双路画面实时合成器（Core Image 实现）
/// -------------------------------------------------------------
/// 输入：两路 BGRA CVPixelBuffer（方向已由连接层旋转好）
/// 输出：目标分辨率的 BGRA CVPixelBuffer，供 AVAssetWriter 像素适配器写入。
///
/// 支持两种构图：
///  - 等分分屏：竖屏上下等分 / 横屏左右等分（A 为主路，B 为副路）
///  - 画中画：按当前帧的构图选择主画面和小窗
/// 所有镜头画面统一 aspect-fill 铺满目标区域（居中裁剪），与原生相机观感一致。
final class VideoCompositor {

    private let ciContext = CIContext(options: [CIContextOption.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolWidth: Int32 = 0
    private var poolHeight: Int32 = 0
    private var poolFormat: OSType = 0

    /// 仅缓存最后一套局部坐标遮罩及边框。平移或交换时不重建，不引用相机帧。
    private struct WindowDecoration {
        let size: CGSize
        let radius: CGFloat
        let appearance: PiPAppearance
        let mask: CIImage?
        let rim: CIImage?
    }
    private var decoration: WindowDecoration?

    /// 合成一帧画面
    /// - Parameter framing: 当前帧对应的小窗位置、宽度、圆角和主副顺序。
    /// - 像素格式自适应：输入为 10-bit（P010）时全程在 10-bit 域合成，
    ///   输出同格式 P010 并挂 BT.2020/HLG 附件（杜比链路，不落 8-bit）；
    ///   否则维持现有 BGRA + BT.709（SDR 链路）。
    func composite(frameA: CVPixelBuffer,
                   frameB: CVPixelBuffer,
                   layout: PreviewLayout,
                   landscape: Bool,
                   framing: PiPFraming,
                   outputWidth: Int32,
                   outputHeight: Int32) -> CVPixelBuffer? {
        // 杜比判定：输入是否为 10-bit YCbCr（P010 VideoRange / FullRange）
        let inputFormat = CVPixelBufferGetPixelFormatType(frameA)
        let isHDR = inputFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || inputFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let outFormat: OSType = isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        // 色彩空间依赖 sample buffer 自带附件：设备 activeColorSpace 已切
        // HLG/BT.2020（applyFormat 设备级设置），P010 帧应携带正确颜色
        // 附件供 CIImage 推断；render 时再以 HLG 为工作空间兜底（下方
        // colorSpace 参数）。CIImage 无 settingColorSpace API（曾误用，
        // 见 CI 修复记录）。
        let imageA = CIImage(cvPixelBuffer: frameA)
        let imageB = CIImage(cvPixelBuffer: frameB)
        let target = CGRect(x: 0, y: 0,
                            width: CGFloat(outputWidth),
                            height: CGFloat(outputHeight))

        let composed: CIImage
        switch layout {
        case .split:
            composed = makeSplit(a: imageA, b: imageB, landscape: landscape, target: target)
        case .pictureInPicture:
            let mainIsA = framing.primarySlot == .a
            composed = makePiP(main: mainIsA ? imageA : imageB, pip: mainIsA ? imageB : imageA,
                               target: target, composition: framing.composition)
        }

        guard let output = poolPixelBuffer(width: outputWidth, height: outputHeight,
                                           format: outFormat) else {
            return nil
        }
        // 渲染到像素缓冲（自动 GPU 加速）。
        // HDR 链路：输入/输出同为 HLG/BT.2020 色彩空间，用 HLG 色彩空间
        // 做工作空间，避免 8-bit/错误色彩空间中间转换导致偏色。
        let colorSpace: CGColorSpace = isHDR
            ? (CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB())
            : CGColorSpaceCreateDeviceRGB()
        ciContext.render(composed, to: output, bounds: target, colorSpace: colorSpace)

        if isHDR {
            // 10-bit HDR 输出：声明 BT.2020 色原/矩阵 + HLG 传递函数，
            // 与 ModeARecorder 的 AVVideoColorPropertiesKey 配套，编码器
            // 按正确 HDR 颜色转换（否则 HDR 成片偏色/被当 SDR 解码）。
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_2020 as CFString,
                                  .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_2020 as CFString,
                                  .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_ITU_R_2100_HLG as CFString,
                                  .shouldPropagate)
        } else {
            // 显式声明输出像素为 BT.709 全范围 RGB：与 ModeARecorder 的
            // AVVideoColorPropertiesKey 配套，保证 HEVC 编码器按正确矩阵/范围
            // 转换颜色（否则成片偏蓝偏暗、与预览不一致）。
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_709_2 as CFString,
                                  .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2 as CFString,
                                  .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_ITU_R_709_2 as CFString,
                                  .shouldPropagate)
        }
        return output
    }

    // MARK: - 构图

    /// 等分双屏：竖屏 A上/B下，横屏 A左/B右
    private func makeSplit(a: CIImage, b: CIImage,
                           landscape: Bool, target: CGRect) -> CIImage {
        let half: CGRect
        let first: CGRect
        let second: CGRect
        if landscape {
            half = CGRect(x: 0, y: 0, width: target.width / 2, height: target.height)
            first = half
            second = CGRect(x: target.midX, y: 0, width: half.width, height: half.height)
        } else {
            half = CGRect(x: 0, y: 0, width: target.width, height: target.height / 2)
            // CIImage 坐标系原点在左下：y=midY 是画面上半、y=0 是下半。
            // 与预览一致：A 在上、B 在下（原实现 A 在下 B 在上，与预览
            // 上下颠倒——用户实测竖屏分屏合成视频与预览不一致）
            first = CGRect(x: 0, y: target.midY, width: half.width, height: half.height)
            second = half
        }
        let imageA = aspectFill(a, into: first)
        let imageB = aspectFill(b, into: second)
        return imageA.composited(over: imageB).cropped(to: target)
    }

    /// 预览与成片按同一尺寸居中裁切。小窗画面可半透明，边框始终绘制在内侧。
    private func makePiP(main: CIImage, pip: CIImage, target: CGRect,
                         composition: PiPComposition) -> CIImage {
        let mainImage = aspectFill(main, into: target)
        let rect = composition.rect(in: target.size, originAtBottom: true)
        var image = aspectFill(pip, into: rect)
        let style = windowDecoration(size: rect.size, composition: composition)
        let shift = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        if let mask = style.mask {
            let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: rect)
            image = image.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: clear,
                kCIInputMaskImageKey: mask.transformed(by: shift)
            ])
        }
        if let rim = style.rim {
            image = rim.transformed(by: shift).composited(over: image)
        }
        return image.composited(over: mainImage).cropped(to: target)
    }

    private func windowDecoration(size: CGSize, composition: PiPComposition) -> WindowDecoration {
        let appearance = composition.appearance
        let radius = composition.cornerRadius(for: size)
        if let cached = decoration, cached.size == size, cached.radius == radius,
           cached.appearance == appearance { return cached }

        let bounds = CGRect(origin: .zero, size: size)
        let alpha = CGFloat(appearance.opacity)
        let mask = radius > 0 || alpha < 1
            ? filledShape(rect: bounds, radius: radius, color: CIColor(red: 1, green: 1, blue: 1, alpha: alpha))
            : nil
        var rim: CIImage?
        let inset = appearance.border.width(in: size)
        if inset > 0 {
            let tint = appearance.tint.rgb
            let outline = filledShape(rect: bounds, radius: radius,
                                      color: CIColor(red: tint.r, green: tint.g, blue: tint.b, alpha: 1))
            let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: bounds)
            let inner = filledShape(rect: bounds.insetBy(dx: inset, dy: inset),
                                    radius: max(0, radius - inset),
                                    color: CIColor(red: 1, green: 1, blue: 1, alpha: 1))
            rim = clear.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: outline,
                kCIInputMaskImageKey: inner.composited(over: clear)
            ]).cropped(to: bounds)
        }
        let next = WindowDecoration(size: size, radius: radius, appearance: appearance,
                                    mask: mask, rim: rim)
        decoration = next
        return next
    }

    /// 使用 Core Image 矢量生成器，连续缩放不反复开辟整块 CPU 位图。
    private func filledShape(rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        if radius > 0, let rounded = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: rect),
            "inputRadius": radius,
            "inputColor": color
        ])?.outputImage {
            return rounded.cropped(to: rect)
        }
        return CIImage(color: color).cropped(to: rect)
    }

    /// 将图片 aspect-fill 铺满目标矩形（缩放 + 居中裁剪）
    /// 修复：原先 cropRect 从 scaled 原点 (0,0) 开始裁，源画面宽高比
    /// 与目标不同时裁到左/下侧（不居中）。正确做法：超出目标尺寸的轴
    /// **两侧各裁一半**（居中），即先把 scaled 平移到目标矩形左上角对齐
    /// 后再"多退少补"，再裁到目标矩形。
    private func aspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        guard image.extent.width > 0, image.extent.height > 0 else { return image }
        let scale = max(rect.width / image.extent.width,
                        rect.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let sw = image.extent.width * scale
        let sh = image.extent.height * scale
        // 居中：超出目标尺寸的轴，两侧各裁一半（offset 为负表示往回收）
        let offsetX = rect.minX - (sw - rect.width) / 2
        let offsetY = rect.minY - (sh - rect.height) / 2
        let cropRect = CGRect(x: rect.minX, y: rect.minY,
                              width: rect.width, height: rect.height)
        return scaled
            .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
            .cropped(to: cropRect)
    }

    // MARK: - 输出缓冲池（避免每帧分配内存；按像素格式分区缓存）

    private func poolPixelBuffer(width: Int32, height: Int32,
                                 format: OSType) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height || poolFormat != format {
            pool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolWidth = width
            poolHeight = height
            poolFormat = format
        }
        guard let pool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        return pixelBuffer
    }
}
