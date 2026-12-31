#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import DualCamSync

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
        try await writeReframeFixture(a, byte: 28, portrait: true, audio: true)
        try await writeReframeFixture(b, byte: 220, portrait: false, audio: false)
        let source = try await ReframeSource.open(a: a, b: b)
        let edit = ReframeEdit(switchTimes: [0.3])
        let plan = try source.compose(edit)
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
        for symbol in ["pip", "1.circle", "2.circle", "3.circle", "photo.on.rectangle", "film",
                       "exclamationmark.triangle", "arrow.triangle.2.circlepath", "xmark.circle.fill",
                       "arrow.up.and.down.and.arrow.left.and.right", "play.fill", "pause.fill",
                       "backward.frame.fill", "forward.frame.fill", "ellipsis.circle", "checkmark.circle.fill"] {
            XCTAssertNotNil(UIImage(systemName: symbol), symbol)
        }
    }
}
#endif
