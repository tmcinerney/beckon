import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PadAppearanceTests: XCTestCase, OffscreenControls {
    private let domain = "test.beckon.appearance.\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    func testCapsKeepSeparateFinishesWhenRemovedAndRefitted() throws {
        let singles = ControlLayoutPresentation(layer: nil, caps: [])
        let pair = try XCTUnwrap(KeyPair(12, 11))
        let tall = try XCTUnwrap(KeyPair(11, 8))
        let merged = ControlLayoutPresentation(layer: nil, caps: [pair])
        let vertical = ControlLayoutPresentation(layer: nil, caps: [tall])
        let left = try XCTUnwrap(CapPosition(singles[.key(11)]))
        let right = try XCTUnwrap(CapPosition(singles[.key(12)]))
        let wide = try XCTUnwrap(CapPosition(merged[.key(12)]))
        XCTAssertEqual(wide, CapPosition(merged[.key(11)]))
        XCTAssertNotEqual(wide, left)
        for other in [Control.stick, .dial, .sensor] {
            XCTAssertNil(CapPosition(singles[other]))
        }
        var style = PadAppearance()
        XCTAssertEqual(style.finish(for: try XCTUnwrap(CapPosition(singles[.key(1)]))), .frosted)
        XCTAssertEqual(style.finish(for: wide), .black)
        style.set(.white, for: left)
        style.set(.black, for: right)
        style.set(.frosted, for: wide)
        style.defaultFinish = .white
        XCTAssertEqual(style.finish(for: left), .white)
        XCTAssertEqual(style.finish(for: right), .black)
        XCTAssertEqual(style.finish(for: wide), .frosted)
        XCTAssertEqual(style.finish(for: try XCTUnwrap(CapPosition(vertical[.key(11)]))), .white)
        style.set(nil, for: wide)
        XCTAssertEqual(style.finish(for: wide), .white)
        XCTAssertFalse(style.customized(wide))
        XCTAssertTrue(style.customized(right))
    }

    func testUnreadableAppearanceFallsBackAndResetsOnlyItsOwnPreference() {
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "other")
        defaults.set(Data("invalid".utf8), forKey: AppearancePreferences.key)
        let storage = AppearancePreferences(defaults: defaults)
        XCTAssertEqual(storage.value, PadAppearance())
        storage.value.shell = .white
        storage.value.frostedFrame = true
        storage.value.defaultFinish = .black
        let restored = AppearancePreferences(defaults: defaults).value
        XCTAssertEqual(restored.shell, .white)
        XCTAssertTrue(restored.frostedFrame)
        XCTAssertEqual(restored.defaultFinish, .black)
        storage.value = PadAppearance()
        XCTAssertNil(defaults.data(forKey: AppearancePreferences.key))
        XCTAssertTrue(defaults.bool(forKey: "other"))
    }

    func testEditingTheFittedMicChangesOnlyItsPreviewOnEveryLayer() async throws {
        let fixture = try await DailySetupFixture(micLayers: [1, 2, 3, 4])
        defer { fixture.remove(); defaults.removePersistentDomain(forName: domain) }
        let monitor = fixture.monitor
        let groups = try await fixture.choices()
        let voice = try XCTUnwrap(groups.first { $0.id == FixtureVoice.actionID }?.options.first)
        var prefs = monitor.preferences
        XCTAssertTrue(prefs.bind(voice, to: DailySetupFixture.mic, in: fixture.layout))
        prefs.setKeyLighting(.presses, for: .bluetooth, layout: fixture.layout)
        let saved = await monitor.savePreferences(prefs, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review, includeLayerSettings: true)
        XCTAssertTrue(enabled)
        let revision = monitor.settingsRevision
        let visibility = PreviewVisibility()
        visibility.visible = true
        let screen = exampleWindow(monitor, selection: .key(12), visibility: visibility, defaults: defaults,
                                   size: .init(width: 982, height: 728))
        defer { screen.close() }
        try await screen.settle()
        try await press("Frosted keycap", .button, in: screen)
        let controls = ControlLayoutPresentation(layer: nil, caps: prefs.caps)
        let wide = try XCTUnwrap(CapPosition(controls[.key(11)]))
        XCTAssertEqual(AppearancePreferences(defaults: defaults).value.finish(for: wide), .frosted)
        try screen.captureFixture("Frosted-mic")
        try await press("3 · Editor", .button, in: screen)
        XCTAssertTrue(text(in: screen.host).contains("Use default"))
        try await press("Use default", .link, in: screen)
        XCTAssertFalse(AppearancePreferences(defaults: defaults).value.customized(wide))
        try await press("2 · Rex", .button, in: screen)
        try await press("Frosted keycap", .button, in: screen)
        XCTAssertTrue(fixture.base.feed.lights.isEmpty)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
        XCTAssertEqual(monitor.session.active, DailySetupFixture.layer)
        XCTAssertEqual(monitor.settingsRevision, revision)
        XCTAssertEqual(monitor.bindings.active.count, 3)
        XCTAssertFalse(monitor.editing)
        monitor.receive(.activity(1, .edge(route: "SA_24", down: true), 100, .ready, true))
        await monitor.bindings.job?.value
        monitor.receive(.activity(1, .edge(route: "SA_23", down: true), 120, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_24", down: false), 310, .ready, true))
        try await screen.settle()
        XCTAssertEqual(fixture.voice.events, ["down"])
        XCTAssertEqual(fixture.base.feed.lights.last?.keys, [11, 12])
        XCTAssertEqual(fixture.base.feed.lights.last?.appearance, .solid(color: 0xff0000, brightness: 0.25))
        XCTAssertEqual(monitor.feedback.indicators[DailySetupFixture.mic], .shortcut)
        try screen.captureFixture("Frosted-mic-held")
        monitor.receive(.activity(1, .edge(route: "SA_23", down: false), 1200, .ready, false))
        try await screen.settle()
        XCTAssertEqual(fixture.voice.events, ["down", "up"])
        XCTAssertEqual(monitor.session.completed, 1)
        XCTAssertEqual(fixture.base.feed.lights.last?.appearance, .clear)
        XCTAssertNil(monitor.feedback.indicators[DailySetupFixture.mic])
        XCTAssertEqual(monitor.settingsRevision, revision)
    }

    func testDeviceAppearanceIsEditableOfflineAndPersistsWithoutTouchingHardware() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: domain) }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        let layout = try DailySetupFixture.makeLayout()
        let window = OffscreenWindow(PreviewWindow(monitor: monitor, readOffline: { .success(layout) },
                                                   appearanceDefaults: defaults)
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 600))
        defer { window.close() }
        try await window.pick("Device")
        try await press("White shell", .button, in: window)
        XCTAssertEqual(AppearancePreferences(defaults: defaults).value.shell, .white)
        try window.captureFixture("White-compact")
        try await press("Frosted frame", .checkBox, in: window)
        XCTAssertTrue(AppearancePreferences(defaults: defaults).value.frostedFrame)
        try await window.pick("White")
        XCTAssertEqual(AppearancePreferences(defaults: defaults).value.defaultFinish, .white)
        // Exercise the same window across an appearance change without
        // changing the test runner's system preferences or the chosen shell.
        for mode in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            window.window.appearance = try XCTUnwrap(NSAppearance(named: mode))
            try await window.settle()
            let image = try window.bitmap()
            let background = try XCTUnwrap(image.colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB))
            XCTAssertEqual(background.brightnessComponent > 0.5, mode == .aqua)
            XCTAssertEqual(AppearancePreferences(defaults: defaults).value.shell, .white)
        }
        try window.captureFixture("Pro-frame")
        try await window.pick("Black")
        try await press("Key 7", .button, in: window)
        try await press("White keycap", .button, in: window)
        let state = AppearancePreferences(defaults: defaults).value
        let cap = try XCTUnwrap(CapPosition(ControlLayoutPresentation(layer: nil, caps: [])[.key(7)]))
        XCTAssertEqual(state.finish(for: cap), .white)
        XCTAssertTrue(state.frostedFrame)
        XCTAssertEqual(state.shell, .white)
        XCTAssertEqual(state.defaultFinish, .black)
        let reopened = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(7),
                                                     readOffline: { .success(layout) }, appearanceDefaults: defaults)
            .environment(\.accessibilityEnabled, true))
        defer { reopened.close() }
        try await reopened.settle()
        XCTAssertTrue(text(in: reopened.host).contains("Use default"))
        try await press("Black keycap", .button, in: reopened)
        XCTAssertEqual(AppearancePreferences(defaults: defaults).value.finish(for: cap), .black)
        try await press("Use default", .link, in: reopened)
        XCTAssertFalse(AppearancePreferences(defaults: defaults).value.customized(cap))
        try await reopened.pick("Device")
        let picker = try reopened.segmentedControl(named: "Mixed")
        XCTAssertEqual(picker.label(forSegment: picker.selectedSegment), "Black")
        XCTAssertEqual(AppearancePreferences(defaults: defaults).value.shell, .white)
        try await press("Black shell", .button, in: reopened)
        try await press("Frosted frame", .checkBox, in: reopened)
        try await reopened.pick("Mixed")
        XCTAssertNil(defaults.data(forKey: AppearancePreferences.key))
        XCTAssertNil(monitor.session.layout)
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertTrue(fixture.feed.lights.isEmpty)
    }
}
