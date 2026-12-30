import AppKit
import AppActivation
import BeckonActions
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

private struct LightDraftHost: View {
    let pin: KeyBinding
    let layout: InputLayout
    @State var value: PadPreferences
    let changed: (PadPreferences) -> Void

    var body: some View {
        let binding = Binding(get: { value }, set: { next in
            value = next
            changed(next)
        })
        BindingLightEditor(pin: pin, layout: layout, preferences: binding, agents: false)
    }
}

@MainActor
final class BindingLightEditorTests: XCTestCase, OffscreenControls {
    func testMergedShortcutSupportsEditingTheNativeColorAndAnimatedEffectWithoutRunningIt() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let original = fixture.monitor.preferences
        var value = original
        let key = DailySetupFixture.mic
        let shortcut = try HeldShortcutActions.choice(keyCode: 2, modifiers: [.control, .option, .command])
        XCTAssertTrue(value.bind(shortcut, to: key, in: fixture.layout))
        value.setKeyLighting(.presses, for: .bluetooth, layout: fixture.layout)
        let originalPin = try XCTUnwrap(value.binding(for: key))
        XCTAssertTrue(value.setLight(.init(color: 0xff0000, effect: .breathe), for: .press,
                                     on: originalPin, in: fixture.layout))
        let pin = try XCTUnwrap(value.binding(for: key))
        let editor = LightDraftHost(pin: pin, layout: fixture.layout, value: value, changed: { value = $0 })
        let window = OffscreenWindow(editor.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
            size: .init(width: 410, height: 440))
        defer { window.close() }
        try await window.settle()
        XCTAssertTrue(text(in: window.host).contains("While held"))
        XCTAssertTrue(text(in: window.host).contains("#FF0000"))
        XCTAssertTrue(nodes(in: window.host).contains { $0.accessibilityRole?() == .popUpButton })
        let well = try XCTUnwrap(window.controls(NSColorWell.self).first)
        well.color = NSColor(srgbRed: 0.2, green: 0.6, blue: 1, alpha: 1)
        XCTAssertTrue(well.sendAction(try XCTUnwrap(well.action), to: try XCTUnwrap(well.target)))
        try await window.settle()
        XCTAssertTrue(text(in: window.host).contains("#3399FF"))
        let speed = try control("Speed", .slider, window.host)
        XCTAssertEqual(speed.accessibilityPerformIncrement?(), true)
        try await window.settle()
        try window.captureFixture("Wide-shortcut-light")
        XCTAssertNotEqual(value.binding(for: key), pin)
        XCTAssertFalse(text(in: window.host).contains("Apply to draft"))
        let restored = try PadPreferenceDocument.decode(JSONEncoder().encode(PadPreferenceDocument(value)))
        let updated = try XCTUnwrap(restored.binding(for: key))
        XCTAssertEqual(updated.keys, [11, 12])
        XCTAssertEqual(updated.target, shortcut.id)
        let light = try XCTUnwrap(updated.light(for: .press))
        XCTAssertEqual(light.color, 0x3399ff)
        XCTAssertEqual(light.effect, .breathe)
        XCTAssertGreaterThan(light.speed, 0.5)
        XCTAssertEqual(try fixture.base.store.load().preferences, original)
        XCTAssertTrue(fixture.base.feed.lights.isEmpty)
    }

    func testNativeEditorRendersColorSpeedAndResetOnlyTouchesTheDraft() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let original = fixture.monitor.preferences
        var prefs = original
        let first = try XCTUnwrap(prefs.bindings.first)
        let light = BindingLight(color: 0x8f39f1, effect: .pulse, brightness: 0.74, speed: 0.65)
        XCTAssertTrue(prefs.setLight(light, for: .working, on: first, in: fixture.layout))
        prefs.setKeyLighting(.agents, for: .bluetooth, layout: fixture.layout)
        let saved = try XCTUnwrap(prefs.binding(for: first.id))
        let editor = BindingLightEditor(pin: saved, layout: fixture.layout,
                                        preferences: Binding(get: { prefs }, set: { prefs = $0 }),
                                        agents: true, event: .working)
        let sheet = OffscreenWindow(editor.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
                                    size: .init(width: 410, height: 456))
        defer { sheet.close() }
        try await sheet.settle()
        let labels = text(in: sheet.host)
        XCTAssertTrue(labels.contains(light.hex))
        XCTAssertNotNil(try control("Speed", .slider, sheet.host))
        XCTAssertNotNil(try control("Brightness", .slider, sheet.host))
        try sheet.captureFixture("Binding-light")
        try await press("Use default", .button, in: sheet)
        XCTAssertEqual(prefs.binding(for: first.id), first)
        XCTAssertEqual(try fixture.base.store.load().preferences, original)
        XCTAssertTrue(fixture.base.feed.lights.isEmpty)
    }

    func testPreviewAndHardwareResolveSameEventsAndStaleEditorCannotReplaceBinding() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        var prefs = fixture.monitor.preferences
        let pin = try XCTUnwrap(prefs.bindings.first)
        let other = try XCTUnwrap(prefs.bindings.last)
        var draft = BindingLightDraft(pin)
        draft[.press] = .init(color: 0x8bad00, effect: .pulse, brightness: 0.7, speed: 0.11)
        draft[.done] = .init(color: 0x112233, effect: .breathe, brightness: 0.8, speed: 0.6)
        let result = try XCTUnwrap(draft.applying(to: prefs, in: fixture.layout))
        let updated = try XCTUnwrap(result.binding(for: pin.id))
        let lights = DisplayLighting(saved: nil)
        for event in [BindingLight.Event.press, .done] {
            let indicator = event.indicator(for: .tap)
            let pattern = lights.pattern(selected: false, indicator: indicator, showAgentLights: true, binding: updated)
            let hardware = try XCTUnwrap(indicator.light(for: updated))
            XCTAssertEqual(pattern, hardware.pattern)
            XCTAssertEqual(pattern?.rgb, draft[event].color)
            XCTAssertEqual(pattern?.speed, draft[event].speed)
        }
        XCTAssertEqual(result.binding(for: other.id), other)
        prefs.remove(pin)
        XCTAssertNil(draft.applying(to: prefs, in: fixture.layout))
        XCTAssertNil(draft.applying(to: result, in: fixture.layout))
    }

    func testRGBAndAnimationMapping() {
        for rgb: UInt32 in [0x000000, 0x12abff, 0xf06007, 0xffffff] {
            XCTAssertEqual(BindingLight.rgb(BindingLight(color: rgb).tint), rgb)
        }
        let options = BindingLight.Effect.allCases
        XCTAssertEqual(options.map(\.title), ["Off", "Solid", "Breathe", "Soft pulse", "Rainbow"])
        for effect in options {
            let light = BindingLight(color: 0x778899, effect: effect)
            XCTAssertEqual(light.pattern?.style.moves ?? false, effect.animated)
        }
    }
}
