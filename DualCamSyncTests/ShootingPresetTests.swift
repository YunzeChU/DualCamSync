import XCTest
@testable import DualCamSync

final class ShootingPresetTests: XCTestCase {
    private func configuration(layout: DualCamSync.PreviewLayout = .pictureInPicture, hdr: Bool = true,
                               preset: ResolutionPreset = .uhd30, b: String = "front",
                               mode: RecordingMode = .dualFiles) -> ShootingConfiguration {
        var framing = PiPFraming(primarySlot: .b)
        framing.composition.widthFraction = 0.35
        framing.composition.center = CGPoint(x: 0.3, y: 0.7)
        return ShootingConfiguration(cameraAID: "wide", cameraBID: b, preset: preset,
                                     layout: layout, mode: mode, hdr: hdr, spatialAudio: true,
                                     stabilizeA: true, stabilizeB: false, framing: framing)
    }

    func testNamedPresetsRetainControlsAndFramingAcrossLaunchRenameAndDelete() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ShootingPresetStore(defaults: defaults)
        let first = configuration()
        try store.save(name: "  旅行  ", configuration: first)
        let id = try XCTUnwrap(store.presets.first?.id)
        try store.save(name: "访谈", configuration: configuration(layout: .split))
        let restored = ShootingPresetStore(defaults: defaults)
        XCTAssertEqual(restored.presets.map(\.name), ["访谈", "旅行"])
        XCTAssertEqual(restored.presets.last?.configuration, first)
        try restored.save(name: "日常", configuration: first, replacing: id)
        XCTAssertEqual(restored.presets.last?.id, id)
        XCTAssertEqual(restored.presets.last?.name, "日常")
        try restored.delete(id: id)
        XCTAssertEqual(ShootingPresetStore(defaults: defaults).presets.map(\.name), ["访谈"])
    }

    func testBadRecordDoesNotEraseOtherPresetsOrUnknownRecords() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let unknown = Data([0, 1, 2])
        defaults.set([unknown], forKey: ShootingPresetStore.storageKey)
        let store = ShootingPresetStore(defaults: defaults)
        XCTAssertTrue(store.hasUnreadableData)
        XCTAssertTrue(store.presets.isEmpty)
        try store.save(name: "A", configuration: configuration())
        XCTAssertThrowsError(try store.save(name: "a", configuration: configuration()))
        XCTAssertThrowsError(try store.save(name: " ", configuration: configuration()))
        XCTAssertThrowsError(try store.save(name: "B", configuration: configuration(b: "wide")))
        XCTAssertEqual(ShootingPresetStore(defaults: defaults).presets.count, 1)
        XCTAssertEqual((defaults.array(forKey: ShootingPresetStore.storageKey) as? [Data])?.last, unknown)
        defaults.set("unknown", forKey: ShootingPresetStore.storageKey)
        let blocked = ShootingPresetStore(defaults: defaults)
        XCTAssertTrue(blocked.blocked)
        XCTAssertThrowsError(try blocked.save(name: "C", configuration: configuration()))
        XCTAssertEqual(defaults.string(forKey: ShootingPresetStore.storageKey), "unknown")
    }

    func testDeletingCorruptDuplicateIDDoesNotResurrectPresetAfterRestart() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let id = UUID()
        let row = ShootingPreset(id: id, name: "访谈", configuration: configuration())
        let data = try JSONEncoder().encode(row)
        let unknown = Data([123])
        defaults.set([data, unknown, data], forKey: ShootingPresetStore.storageKey)
        let store = ShootingPresetStore(defaults: defaults)
        XCTAssertEqual(store.presets, [row])
        try store.delete(id: id)
        XCTAssertTrue(ShootingPresetStore(defaults: defaults).presets.isEmpty)
        XCTAssertEqual(defaults.array(forKey: ShootingPresetStore.storageKey) as? [Data], [unknown])
    }

    func testLayoutAloneDoesNotRebuildButDeviceOrFormatChangeDoes() {
        let original = configuration()
        XCTAssertFalse(configuration(layout: .split).needsSessionChange(from: original))
        XCTAssertTrue(configuration(hdr: false).needsSessionChange(from: original))
        XCTAssertTrue(configuration(preset: .hd60).needsSessionChange(from: original))
        XCTAssertTrue(configuration(b: "ultra").needsSessionChange(from: original))
        XCTAssertTrue(configuration(mode: .composite).needsSessionChange(from: original))
    }

    func testFailedConfigurationOrSilentFallbackRunsRecoveryExactlyOnce() {
        let requested = configuration()
        for actual in [nil, configuration(hdr: false), configuration(preset: .hd30)] {
            var restores = 0
            XCTAssertThrowsError(try requested.apply(change: { actual }, restore: { restores += 1 }))
            XCTAssertEqual(restores, 1)
        }
        var changes = 0
        XCTAssertNoThrow(try requested.apply(change: { changes += 1; return requested },
                                             restore: { XCTFail("Unexpected rollback") }))
        XCTAssertEqual(changes, 1)
        XCTAssertThrowsError(try requested.apply(change: { throw ShootingPresetError.sessionUnavailable },
                                                restore: { throw ShootingPresetError.missingCamera })) { error in
            guard let failure = error as? ShootingPresetError, case .recoveryFailed = failure else {
                return XCTFail("Must distinguish rollback failure")
            }
        }
    }

    func testBlockedOrMissingHardwareNeverStartsConfigurationOrAltersLocation() {
        let camera = CameraManager()
        camera.includeLocation = true
        let preset = ShootingPreset(id: UUID(), name: "旅行", configuration: configuration())
        for (starting, recording, finalizing, countdown) in [
            (true, false, false, false), (false, true, false, false),
            (false, false, true, false), (false, false, false, true)
        ] {
            camera.isStarting = starting
            camera.isRecording = recording
            camera.isFinalizing = finalizing
            XCTAssertThrowsError(try camera.applyShootingPreset(preset, countingDown: countdown)) {
                XCTAssertEqual($0 as? ShootingPresetError, .busy)
            }
            XCTAssertEqual(camera.isRecording, recording)
        }
        XCTAssertThrowsError(try camera.applyShootingPreset(preset, countingDown: false)) {
            XCTAssertEqual($0 as? ShootingPresetError, .missingCamera)
        }
        XCTAssertEqual(camera.previewGeneration, 0)
        XCTAssertTrue(camera.includeLocation)
    }
}
