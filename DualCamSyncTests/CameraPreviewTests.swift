#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import DualCamSync

extension XCTestCase {
    /// 只绘制测试传入的 SwiftUI 树。固定子控制器尺寸不会改变宿主的界面方向或截取其他窗口。
    @MainActor
    @discardableResult
    func attachDCSPreview<V: View>(_ view: V, named name: String, size: CGSize) async throws -> UIImage {
        let bounds = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: view
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.colorScheme, .dark)
            .frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let window = captureTestWindow(bounds: bounds)

        let container = UIViewController()
        window.overrideUserInterfaceStyle = .dark
        window.isUserInteractionEnabled = false
        window.rootViewController = container
        container.addChild(host)
        let surface = try XCTUnwrap(host.view)
        surface.backgroundColor = .black
        surface.autoresizingMask = []
        surface.frame = bounds
        container.view.addSubview(surface)
        host.didMove(toParent: container)
        window.isHidden = false
        defer {
            window.isHidden = true
            host.willMove(toParent: nil)
            surface.removeFromSuperview()
            host.removeFromParent()
            window.rootViewController = nil
        }

        container.view.layoutIfNeeded()
        surface.layoutIfNeeded()
        // 留出一次显示事务，确保滚动区域、玻璃按钮和导航栏已提交。
        try await Task.sleep(for: .milliseconds(300))
        surface.frame = bounds
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        var complete = false
        var image = renderer.image { _ in
            complete = surface.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        if !complete || !hasVisibleContrast(image) {
            // 无宿主时 drawHierarchy 可能没有可用的屏幕快照，仍绘制同一棵视图树。
            image = renderer.image { context in surface.layer.render(in: context.cgContext) }
        }
        let raster = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(raster.width, Int(size.width * format.scale))
        XCTAssertEqual(raster.height, Int(size.height * format.scale))
        XCTAssertTrue(hasVisibleContrast(image), "空白的模拟取景截图 \(name)")
        let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = "DCSPreview-\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
        return image
    }

    @MainActor
    private func hasVisibleContrast(_ image: UIImage) -> Bool {
        guard let image = image.cgImage else { return false }
        let side = 64
        var samples = [UInt8](repeating: 0, count: side * side * 4)
        samples.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
        }
        var index: Int = 0
        var minimum: Int = 765
        var maximum: Int = 0
        while index < samples.count {
            let red: Int = Int(samples[index])
            let green: Int = Int(samples[index + 1])
            let blue: Int = Int(samples[index + 2])
            let brightness: Int = red + green + blue
            minimum = min(minimum, brightness)
            maximum = max(maximum, brightness)
            index += 4
        }
        return maximum - minimum > 120
    }
}

final class CameraPreviewTests: XCTestCase {
    @MainActor
    func testPortraitScreens() async throws {
        try await capture("MainPortrait", device: .pro)
        try await capture("RecordingPortrait", device: .proMax, recording: true)
        try await capture("FunctionPortrait", device: .pro, panel: .function)
        try await capture("SettingsPortrait", device: .pro, panel: .settings)
        try await capture("PermissionDenied", denied: true)
    }

    @MainActor
    func testLandscapeScreens() async throws {
        try await capture("MainLandscape", landscape: true, device: .proMax)
        try await capture("FunctionLandscape", landscape: true, device: .pro, panel: .function)
        try await capture("SettingsLandscape", landscape: true, device: .pro, panel: .settings, mode: .composite)
        try await capture("RecordingLandscape", landscape: true, recording: true, warnings: true)
    }

    @MainActor
    func testCompactScreens() async throws {
        try await capture("SmallLargeText", device: .compact, panel: .function, type: .accessibility1)
        try await capture("SmallLandscape", landscape: true, device: .compact, panel: .settings)
    }

    @MainActor
    func testExpandedOptionsAndSplitScreen() async throws {
        try await capture("PiPStyles", panel: .function, mode: .composite, section: "pip")
        try await capture("AssistOptions", panel: .function, section: "assists")
        try await capture("SplitGrid", mode: .composite, splitGrid: true)
    }

    @MainActor
    func testShutterClearance() async throws {
        let size = CGSize(width: 375, height: 667)
        let controls = CaptureControlLayout(size: size, insets: .zero)
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        var overlap = PiPFraming()
        overlap.composition.appearance.form = .circle
        overlap.composition.widthFraction = PiPComposition.minimumWidthFraction
        overlap.composition.center = CGPoint(x: (controls.shutter.x - controls.canvas.minX) / controls.canvas.width,
                                             y: (controls.shutter.y - controls.canvas.minY) / controls.canvas.height)
        camera.setPiPFraming(overlap, in: controls.canvas.size)
        camera.isRecording = true
        camera.recordingElapsed = 12
        let ui = CameraUIState(assists: ShootingAssists(defaults: nil))
        let screen = CameraView(previewing: camera, ui: ui, insets: .zero) { slot in
            AnyView(SyntheticLandscape(slot: slot))
        }
        let image = try await attachDCSPreview(screen, named: "ShutterClearance", size: size)
        try checkShutter(in: image, controls: controls, recording: true, name: "ShutterClearance")
        XCTAssertNotEqual(camera.pipFraming, overlap)
        XCTAssertEqual(camera.pipFraming, controls.settled(overlap))
        let bottom = controls.canvas.minY + camera.pipFraming.composition.rect(in: controls.canvas.size).maxY
        let gap = controls.shutter.y - CaptureControlLayout.shutterOuterRadius - bottom
        XCTAssertEqual(gap, 8, accuracy: 0.01)
        XCTAssertGreaterThan(controls.shutter.y - controls.center(of: camera.pipFraming).y, 64)
        XCTAssertTrue(camera.isRecording)
        XCTAssertFalse(camera.session.isRunning)
    }

    private enum Panel { case function, settings }

    // Logical view sizes and simulated window insets, independent of the CI host.
    private enum Device: CaseIterable {
        case compact, regular, pro, proMax

        func geometry(landscape: Bool) -> (CGSize, UIEdgeInsets) {
            let portrait: CGSize
            switch self {
            case .compact: portrait = CGSize(width: 320, height: 568)
            case .regular: portrait = CGSize(width: 393, height: 852)
            case .pro: portrait = CGSize(width: 402, height: 874)
            case .proMax: portrait = CGSize(width: 440, height: 956)
            }
            let size = landscape ? CGSize(width: portrait.height, height: portrait.width) : portrait
            guard self != .compact else { return (size, .zero) }
            let notch: CGFloat = self == .regular ? 59 : 62
            let insets = landscape
                ? UIEdgeInsets(top: self == .regular ? 0 : 20, left: notch,
                               bottom: self == .regular ? 21 : 20, right: notch)
                : UIEdgeInsets(top: notch, left: 0, bottom: 34, right: 0)
            return (size, insets)
        }
    }

    @MainActor
    private func capture(_ name: String, landscape: Bool = false, device: Device = .regular,
                         panel: Panel? = nil, type: DynamicTypeSize = .large,
                         recording: Bool = false, warnings: Bool = false,
                         denied: Bool = false, mode: RecordingMode = .dualFiles,
                         section: String? = nil, splitGrid: Bool = false) async throws {
        let (size, insets) = device.geometry(landscape: landscape)
        let controls = CaptureControlLayout(size: size, insets: insets)

        let camera = CameraManager(previewOnly: true)
        if denied {
            camera.configureDeniedPreviewForTesting()
            XCTAssertNotNil(camera.missingPermissionSummary)
        } else {
            camera.configureLensPreviewForTesting()
            XCTAssertTrue(camera.captureAccessReady)
        }
        camera.interfaceOrientation = landscape ? .landscapeRight : .portrait
        camera.mode = mode
        if recording {
            camera.isRecording = true
            camera.recordingElapsed = 73
        }
        if warnings {
            camera.configurePreviewWarningsForTesting()
            XCTAssertNotNil(camera.recordingProgressHint)
            XCTAssertNotNil(camera.pressureHint)
        }
        let ui = CameraUIState(assists: ShootingAssists(defaults: nil))
        ui.showingFunction = panel == .function
        ui.showingSettings = panel == .settings
        let expansion = FunctionPanelExpansion()
        expansion.key = section
        if section == "pip" {
            var framing = camera.pipFraming
            framing.composition.appearance = PiPAppearance(form: .circle, border: .fine, tint: .gold,
                                                           opacity: 0.85, snapToEdges: true)
            camera.setPiPFraming(framing, in: controls.canvas.size)
        } else if section == "assists" {
            ui.assists.delay = .five
            ui.assists.grid = true
            ui.assists.safeArea = true
            ui.assists.compact = true
        } else if splitGrid {
            camera.layout = .split
            ui.assists.grid = true
        }
        let screen = CameraView(previewing: camera, ui: ui, insets: insets) { slot in
            AnyView(SyntheticLandscape(slot: slot))
        }
        let view = screen.environment(\.dynamicTypeSize, type).environment(expansion)
        let image = try await attachDCSPreview(view, named: name, size: size)
        if panel == nil && !denied && !warnings && !splitGrid {
            try checkShutter(in: image, controls: controls, recording: recording, name: name)
        }
        XCTAssertFalse(camera.session.isRunning)
        XCTAssertEqual(camera.isRecording, recording)
        XCTAssertTrue(camera.pendingVideoURLs.isEmpty)
    }

    private struct RGB: CustomStringConvertible {
        let red: Int
        let green: Int
        let blue: Int
        var brightest: Int { max(red, green, blue) }
        var darkest: Int { min(red, green, blue) }
        var isRed: Bool { red > 145 && red > max(green, blue) + 65 }
        var description: String { "RGB(\(red), \(green), \(blue))" }
    }

    /// 在实际导出的图上沿快门中心向下（横屏向右）取样。小片区域求平均，
    /// 避开描边抗锯齿和玻璃高光。只依赖测试风景图，不会读取相册或屏幕。
    @MainActor
    private func checkShutter(in image: UIImage, controls: CaptureControlLayout,
                              recording: Bool, name: String) throws {
        let raster = try XCTUnwrap(image.cgImage)
        let center = controls.shutter
        let edge = controls.landscape ? controls.canvas.maxX - center.x : controls.canvas.maxY - center.y
        let radius = CaptureControlLayout.shutterOuterRadius
        XCTAssertEqual(edge - radius, 16, accuracy: 0.5, "\(name) white ring to canvas edge")

        func sample(_ offset: CGFloat, width: CGFloat = 3) throws -> RGB {
            let x = center.x + (controls.landscape ? offset : 0)
            let y = center.y + (controls.landscape ? 0 : offset)
            let side = (width * image.scale).rounded()
            let area = CGRect(x: (x * image.scale - side / 2).rounded(),
                              y: (y * image.scale - side / 2).rounded(), width: side, height: side)
            let patch = try XCTUnwrap(raster.cropping(to: area), "\(name) missing pixels at \(area)")
            let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: format))
            context.interpolationQuality = .high
            context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return RGB(red: Int(pixel[0]), green: Int(pixel[1]), blue: Int(pixel[2]))
        }

        let core = try sample(0, width: 8)
        let button = try sample(24)
        let ring = try sample(radius - CaptureControlLayout.shutterStroke / 2, width: 2)
        let scene = try sample((radius + edge) / 2, width: 4)
        let bar = try sample(edge + 3.5, width: 2)
        XCTAssertTrue(core.isRed, "\(name) red shutter center \(center): \(core)")
        XCTAssertEqual(button.isRed, !recording, "\(name) circle vs. stop square: \(button)")
        XCTAssertGreaterThan(ring.darkest, 115, "\(name) missing white rim: \(ring)")
        XCTAssertGreaterThan(scene.brightest, 40, "\(name) viewfinder ends inside shutter: \(scene)")
        XCTAssertGreaterThan(scene.brightest - scene.darkest, 12, "\(name) missing landscape: \(scene)")
        XCTAssertLessThan(bar.brightest, 35, "\(name) viewfinder extends into mode bar: \(bar)")
    }

    func testScrollHintDescribesOnlyHiddenContentAndIgnoresBottomPadding() {
        XCTAssertFalse(CapturePanelScrollState.moreBelow(contentHeight: 516, visibleEnd: 500, viewportHeight: 500))
        XCTAssertTrue(CapturePanelScrollState.moreBelow(contentHeight: 800, visibleEnd: 320, viewportHeight: 320))
        XCTAssertTrue(CapturePanelScrollState.moreBelow(contentHeight: 800, visibleEnd: 780, viewportHeight: 320))
        XCTAssertFalse(CapturePanelScrollState.moreBelow(contentHeight: 800, visibleEnd: 784, viewportHeight: 320))
        XCTAssertFalse(CapturePanelScrollState.moreBelow(contentHeight: 800, visibleEnd: 805, viewportHeight: 320))
        XCTAssertFalse(CapturePanelScrollState.moreBelow(contentHeight: 800, visibleEnd: 0, viewportHeight: 0))
    }

    func testPanelStaysInsideSafeAreaAndClearOfTheShutter() {
        var screens = Device.allCases.flatMap { device in
            [false, true].map { device.geometry(landscape: $0) }
        }
        // Preserve the deliberately constrained compact-screen cases as well.
        for landscape in [false, true] {
            screens.append((Device.compact.geometry(landscape: landscape).0,
                            Device.regular.geometry(landscape: landscape).1))
        }
        for (size, insets) in screens {
            let landscape = size.width > size.height
            for recording in [false, true] {
                let layout = CapturePanelLayout(size: size, insets: insets, recording: recording)
                let area = layout.frame
                XCTAssertTrue(CGRect(origin: .zero, size: size).inset(by: insets).contains(area))
                XCTAssertGreaterThanOrEqual(area.width, 260)
                XCTAssertGreaterThanOrEqual(area.height, 180)
                if landscape {
                    XCTAssertLessThanOrEqual(area.maxX, size.width - insets.right - 84)
                } else {
                    XCTAssertLessThanOrEqual(area.maxY, size.height - insets.bottom - 84)
                }
                if recording { XCTAssertGreaterThanOrEqual(area.minY, insets.top + 44) }
            }
        }
    }
}

/// 仅替代相机图像。两路分别绘制湖面山峰和夕阳街景，保留亮天空与深色前景，
/// 其余全部由真实 CameraView、取景几何和控制组件渲染。
struct SyntheticLandscape: View {
    let slot: CameraSlot

    var body: some View {
        Canvas(opaque: true, rendersAsynchronously: false) { context, size in
            let w = size.width
            let h = size.height
            let lake = slot == .a
            let sky: [Color] = lake
                ? [Color(red: 0.31, green: 0.72, blue: 0.92), .white, Color(red: 1, green: 0.74, blue: 0.5)]
                : [Color(red: 0.44, green: 0.20, blue: 0.55), .orange, .yellow]
            let backdrop = Path(CGRect(origin: .zero, size: size))
            context.fill(backdrop, with: .linearGradient(Gradient(colors: sky), startPoint: .zero,
                                                        endPoint: CGPoint(x: 0, y: h * 0.67)))
            let radius = min(w, h) * (lake ? 0.085 : 0.17)
            let sunX = w * (lake ? 0.73 : 0.38)
            let sunY = h * (lake ? 0.32 : 0.36)
            context.fill(Path(ellipseIn: CGRect(x: sunX - radius, y: sunY - radius,
                                                width: 2 * radius, height: 2 * radius)),
                         with: .color(lake ? .white : .yellow))
            if lake {
                let ridges: [[CGFloat]] = [
                    [0.4, 0.43, 0.32, 0.42, 0.36, 0.43, 0.48, 0.4, 0.42, 0.33, 0.46],
                    [0.48, 0.37, 0.45, 0.42, 0.51, 0.55, 0.46, 0.48, 0.41, 0.48, 0.38],
                    [0.51, 0.48, 0.54, 0.58, 0.55, 0.59, 0.56, 0.58, 0.52, 0.43, 0.48]
                ]
                let colors = [Color(red: 0.63, green: 0.72, blue: 0.81),
                              Color(red: 0.32, green: 0.53, blue: 0.66),
                              Color(red: 0.08, green: 0.32, blue: 0.39)]
                for (layer, ridge) in ridges.enumerated() {
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: h))
                    for (i, y) in ridge.enumerated() {
                        path.addLine(to: CGPoint(x: CGFloat(i) * w / CGFloat(ridge.count - 1), y: h * y))
                    }
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.closeSubpath()
                    context.fill(path, with: .color(colors[layer]))
                }
                let water = Path(CGRect(x: 0, y: h * 0.6, width: w, height: h * 0.4))
                context.fill(water, with: .linearGradient(Gradient(colors: [.cyan, .indigo]),
                                                          startPoint: CGPoint(x: 0, y: h * 0.6),
                                                          endPoint: CGPoint(x: 0, y: h)))
                for i in 0..<32 {
                    let x = w * CGFloat((i * 23) % 99) / 100
                    let y = h * (0.6 + CGFloat(i) * 0.012)
                    let line = Path(CGRect(x: x, y: y, width: w * 0.16, height: max(1, h * 0.002)))
                    context.fill(line, with: .color(.white.opacity(0.3)))
                }
            } else {
                for i in 0..<12 {
                    let x = CGFloat(i) * w / 12
                    let y = h * (0.41 + CGFloat((i * 5) % 8) / 24)
                    let building = Path(CGRect(x: x, y: y, width: w / 11, height: h - y))
                    context.fill(building, with: .color(i.isMultiple(of: 2) ? .indigo : .black.opacity(0.8)))
                    for j in 0..<6 where (i + j) % 3 != 0 {
                        let light = Path(CGRect(x: x + w * 0.02, y: y + CGFloat(j + 1) * h * 0.035,
                                                width: w * 0.034, height: h * 0.012))
                        context.fill(light, with: .color(.yellow))
                    }
                }
            }
        }
    }
}
#endif
