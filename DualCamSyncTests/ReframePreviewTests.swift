#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CoreGraphics
import CoreVideo
import SwiftUI
import UIKit
import XCTest
@testable import DualCamSync

extension XCTestCase {
    /// 将取景页使用的两个风景图分别编码为测试视频，再交给真实编辑器读取。
    @MainActor
    func writeLandscapeFixture(_ url: URL, slot: CameraSlot, audio: Bool, frameCount: Int = 120) async throws {
        let renderer = ImageRenderer(content: SyntheticLandscape(slot: slot).frame(width: 320, height: 180))
        renderer.scale = 2
        renderer.isOpaque = true
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 640)
        XCTAssertEqual(image.height, 360)
        let buffer = try landscapeBuffer(from: image)
        try await writeReframeFixture(url, buffer: buffer, frameCount: frameCount, portrait: false, audio: audio)
    }

    private func landscapeBuffer(from image: CGImage) throws -> CVPixelBuffer {
        let properties = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var output: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
                                         kCVPixelFormatType_32BGRA, properties as CFDictionary, &output)
        let buffer = try XCTUnwrap(output)
        guard status == kCVReturnSuccess, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
        else { throw ReframeError.export }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let context = try XCTUnwrap(CGContext(data: pixels, width: image.width, height: image.height,
                                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format))
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        return buffer
    }
}

final class ReframePreviewTests: XCTestCase {
    @MainActor
    func testPresetSheetShowsCurrentAndSavedViews() async throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let camera = CameraManager(previewOnly: true)
        camera.configureLensPreviewForTesting()
        let store = ShootingPresetStore(defaults: defaults)
        let current = try XCTUnwrap(camera.shootingConfiguration)
        let other = ShootingConfiguration(cameraAID: current.cameraAID, cameraBID: current.cameraBID,
                                          preset: .hd30, layout: .split, mode: .composite, hdr: false,
                                          spatialAudio: false, stabilizeA: true, stabilizeB: true,
                                          framing: PiPFraming())
        try store.save(name: "双人访谈", configuration: other)
        try store.save(name: "旅行双机位", configuration: current)
        let view = ShootingPresetSheet(camera: camera, countingDown: false, store: store) {}
        try await attachDCSPreview(view.environment(camera).preferredColorScheme(.dark),
                                   named: "Presets", size: CGSize(width: 393, height: 852))
    }

    @MainActor
    func testImportPageWithoutCameraOrPhotoAccess() async throws {
        try await attachDCSPreview(ReframeEditorView(), named: "ReframeImport",
                                   size: CGSize(width: 393, height: 852))
    }

    @MainActor
    func testLandscapeEditorWithTwoGeneratedClips() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("ReframePreview-\(UUID().uuidString)",
                                                                        isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let a = directory.appendingPathComponent("A.mp4")
        let b = directory.appendingPathComponent("B.mp4")
        try await writeLandscapeFixture(a, slot: .a, audio: true)
        try await writeLandscapeFixture(b, slot: .b, audio: false)
        let source = try await ReframeSource.open(a: a, b: b)
        let edit = ReframeEdit(center: CGPoint(x: 0.21, y: 0.23), widthFraction: 0.34, switchTimes: [2])
        let plan = try source.compose(edit)
        XCTAssertEqual(plan.renderSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(plan.duration, 4, accuracy: 0.05)
        XCTAssertEqual(plan.audioSlot, .a)
        let item = plan.makePlayerItem()
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = item.videoComposition
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        let still = try await generator.image(at: .zero)
        let model = ReframeEditorModel()
        defer { model.clearPreview() }
        model.installPreviewFixture(source: source, plan: plan, edit: edit, still: still.image)
        XCTAssertEqual(model.plan?.switchTimes.count, 1)
        try await attachDCSPreview(ReframeEditorView(model: model), named: "ReframeEdit",
                                   size: CGSize(width: 852, height: 393))
    }

    @MainActor
    func testEditorAndPresetSymbolsExist() {
        for symbol in ["pip", "1.circle", "2.circle", "3.circle", "photo.on.rectangle", "film", "arrow.up",
                       "exclamationmark.triangle", "arrow.triangle.2.circlepath", "xmark.circle.fill",
                       "arrow.up.and.down.and.arrow.left.and.right", "play.fill", "pause.fill",
                       "backward.frame.fill", "forward.frame.fill", "ellipsis.circle", "checkmark.circle.fill"] {
            XCTAssertNotNil(UIImage(systemName: symbol), symbol)
        }
    }
}
#endif
