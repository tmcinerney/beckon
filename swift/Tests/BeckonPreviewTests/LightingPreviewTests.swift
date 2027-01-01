import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class LightingPreviewTests: XCTestCase {
    private func pattern(_ mode: LightPattern.Style, speed: Double = 0.5) throws -> LightPattern {
        try XCTUnwrap(LightPattern(style: mode, rgb: 0xff0080, brightness: 0.8, speed: speed))
    }

    func testAnimationDoesNotRunForAnInvisibleWindowOrInactiveConnection() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        func plays(_ visible: Bool = true, paused: Bool = false, reduce: Bool = false) -> Bool {
            DisplayLighting.shouldAnimate(in: fixture.monitor.session, visible: visible, paused: paused, reduceMotion: reduce)
        }
        XCTAssertFalse(plays())
        fixture.connect(1)
        XCTAssertTrue(plays())
        XCTAssertFalse(plays(false))
        XCTAssertFalse(plays(paused: true))
        XCTAssertFalse(plays(reduce: true))
        XCTAssertFalse(DisplayLighting(saved: fixture.layout[PreviewFixture.first]?.lighting).moves)
        XCTAssertTrue(DisplayLighting(saved: fixture.layout[PreviewFixture.second]?.lighting).moves)
        fixture.monitor.stop()
        XCTAssertFalse(plays())
    }

    func testBreathAndKeyPulseHaveDifferentDepthAndRepeatAtSavedSpeed() throws {
        let breath = try pattern(.effect(.breath))
        let pulse = try pattern(.softPulse)
        func alpha(_ light: LightPattern, _ phase: Double) -> CGFloat {
            NSColor(light.sample(at: 0, elapsed: light.period * phase)).alphaComponent
        }
        for light in [breath, pulse] {
            XCTAssertEqual(alpha(light, 0), 0.8, accuracy: 0.001)
            XCTAssertLessThan(alpha(light, 0.5), alpha(light, 0))
            XCTAssertEqual(alpha(light, 0), alpha(light, 1), accuracy: 0.001)
            XCTAssertGreaterThan(try pattern(light.style, speed: 0.1).period, light.period)
        }
        XCTAssertGreaterThan(alpha(pulse, 0.5), alpha(breath, 0.5))
    }

    func testMovingAndStaticSamplesWrapAroundTheRing() throws {
        for style: LightPattern.Style in [.effect(.solid), .effect(.gradient), .effect(.rainbow), .effect(.snake)] {
            let light = try pattern(style)
            let first = light.sample(at: -0.25, elapsed: 0)
            let later = light.sample(at: -0.25, elapsed: light.period * 0.5)
            XCTAssertEqual(first, light.sample(at: 0.75, elapsed: 0))
            XCTAssertEqual(first, light.sample(at: -0.25, elapsed: light.period))
            XCTAssertEqual(first != later, style.moves)
        }
        XCTAssertNil(LightPattern(style: .effect(.solid), rgb: 0, brightness: 1, speed: 0))
        XCTAssertNil(LightPattern(style: .effect(.rainbow), rgb: 0, brightness: 0, speed: 1))
        XCTAssertNotNil(LightPattern(style: .effect(.rainbow), rgb: 0, brightness: 1, speed: 1))
        XCTAssertNil(PadLightingZone.unknown.pattern)
        XCTAssertNil(PadLightingZone.off.pattern)
    }

    func testKeySamplesNeverOverrideTheOtherKeysOrRingAndDismissalRestoresTheLayer() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let saved = try XCTUnwrap(fixture.layout[PreviewFixture.first]?.lighting)
        let trial = LightingTrial(zone: .key, choice: .style(.softPulse))
        let lights = DisplayLighting(saved: saved, trial: trial)
        XCTAssertEqual(lights.ring, saved.underglow.pattern)
        XCTAssertEqual(lights.keys, saved.backlight.pattern)
        XCTAssertEqual(lights.selectedKey?.style, .softPulse)
        XCTAssertFalse(trial.choices.contains(.style(.effect(.snake))))
        XCTAssertFalse(LightingTrial().choices.contains(.style(.softPulse)))
        let restored = DisplayLighting(saved: saved)
        XCTAssertEqual(restored.selectedKey, saved.backlight.pattern)
        XCTAssertFalse(restored.moves)
        let ringOff = DisplayLighting(saved: saved, trial: LightingTrial(choice: .off))
        XCTAssertNil(ringOff.ring)
        XCTAssertEqual(ringOff.keys, restored.keys)
        XCTAssertEqual(ringOff.selectedKey, restored.selectedKey)
    }

    func testZonePickerResetsTheEffectWithoutContactingThePadOrSavingSettings() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        await fixture.monitor.loadPreferences()
        let before = try fixture.store.load()
        fixture.monitor.start()
        fixture.connect(1)
        let layer = try XCTUnwrap(fixture.layout[PreviewFixture.first])
        var trial = LightingTrial(zone: .backlight, choice: .style(.effect(.breath)))
        let panel = LightingControls(layer: layer,
            trial: Binding(get: { trial }, set: { trial = $0 }), paused: .constant(false))
        let window = OffscreenWindow(panel, size: NSSize(width: 342, height: 325))
        defer { window.close() }
        try await window.pick("Underglow")
        XCTAssertEqual(trial.zone, .underglow)
        XCTAssertEqual(trial.choice, .saved)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertEqual(try fixture.store.load(), before)
    }
}
