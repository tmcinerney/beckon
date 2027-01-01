import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class ReviewLayoutTests: XCTestCase, OffscreenControls {
    func testWideReviewShowsAllSevenBindingsBeforeTheNotesAndCancelLeavesThePadAlone() async throws {
        let rex = PreviewRex(programs: ["workspace-summary", "release-checks", "color-contrast"])
        let fixture = try await DailySetupFixture(rex: rex, micLayers: [1, 2, 3, 4])
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let groups = try await fixture.choices()
        let mic = try XCTUnwrap(groups.first { $0.id == FixtureVoice.actionID }?.options.first)
        var preferences = monitor.preferences
        preferences.setKeyLighting(.agents, for: .bluetooth, layout: fixture.layout)
        for layer in 1...4 {
            let key = PhysicalKey(position: .init(profile: 0, layer: layer), number: 11)
            XCTAssertTrue(preferences.bind(mic, to: key, in: fixture.layout))
        }
        XCTAssertTrue(preferences.bind(rex.destinations[2].reference,
                                       to: .init(position: .init(profile: 0, layer: 4), number: 1), in: fixture.layout))
        let saved = await monitor.savePreferences(preferences, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        monitor.beginBindingReview()
        let window = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 1424, height: 850), style: .titled)
        defer { window.close() }
        try await window.settle()
        try window.captureFixture("ReviewWide")
        try assertVisible("7 bindings ready", in: window)
        for pin in rex.destinations { try assertVisible(pin.title, in: window) }
        try assertVisible("Use this setup", in: window, role: .button)
        let rows = matching("Keys 11 + 12 · Hold", in: window, role: .staticText)
        XCTAssertEqual(rows.count, 4)
        let viewport = window.window.convertToScreen(window.host.convert(window.host.bounds, to: nil))
        for row in rows {
            let frame = try XCTUnwrap(row.accessibilityFrame?())
            XCTAssertTrue(viewport.contains(frame))
            XCTAssertGreaterThan(frame.minY, viewport.minY + 78, "A binding is under the action bar")
        }
        window.window.setContentSize(.init(width: 888, height: 610))
        try await window.settle()
        try window.captureFixture("ReviewDefault")
        try assertVisible("Use this setup", in: window, role: .button)
        try assertVisible("Layer order · On pad 2", in: window)
        try assertVisible(rex.destinations[0].title, in: window)
        try await press("Cancel", .button, in: window)
        XCTAssertFalse(monitor.recovery.reviewing)
        XCTAssertEqual(monitor.preferences, preferences)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(fixture.voice.events.isEmpty && rex.focused.isEmpty)
    }

    func testCompactReviewKeepsEveryLiveLayerAndConsentInitiallyVisible() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        try await bindMic(in: fixture)
        let window = OffscreenWindow(ReviewBindings(monitor: fixture.monitor, access: .isolated, close: {}).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 528, height: 486), style: .titled)
        defer { window.close() }
        try await window.settle()
        XCTAssertLessThanOrEqual(window.host.bounds.height, 486)
        try window.captureFixture("ReviewCompact")

        try assertVisible("Layer order · On pad 2", in: window)
        for layer in ["1 · Home", "2 · Rex", "3 · Editor", "4 · Notes", "5 · Chat"] {
            try assertVisible(layer, in: window)
        }
        try assertVisible("3 bindings ready", in: window)
        try assertVisible("Key assignments", in: window)
        try assertVisible("I checked the order. Enable app linking and pad lights.", in: window)
        try assertVisible("Use keys only", in: window)
        let accessible = text(in: window.host)
        XCTAssertTrue(accessible.contains { $0.contains("Keys 11 + 12 · Hold") })
        XCTAssertTrue(accessible.contains { $0.contains(fixture.voice.disclosure) })
        XCTAssertFalse(fixture.monitor.mappingConfirmed)
        XCTAssertFalse(fixture.monitor.bindings.enabled)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
    }

    func testCompactReviewKeepsTalkerRecoveryVisibleAndCheckAgainDoesNotEnable() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        try await bindMic(in: fixture)
        fixture.voice.blocked = "Open Talker before enabling this binding."
        var system = ShortcutAccess.Services.isolated
        system.closedApp = { URL(fileURLWithPath: "/Applications/Fixture Talker.app") }
        system.canPost = { false }
        let window = OffscreenWindow(ReviewBindings(monitor: fixture.monitor, access: system, close: {}).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 528, height: 486), style: .titled)
        defer { window.close() }
        try await window.settle()
        XCTAssertLessThanOrEqual(window.host.bounds.height, 486)
        try window.captureFixture("ReviewCompactUnavailable")

        try assertVisible("1 binding skipped", in: window)
        try assertVisible("I checked the order. Enable app linking and pad lights.", in: window)
        try assertVisible("To include the mic", in: window)
        try assertVisible("Bluetooth ·", in: window)
        try assertVisible("USB ·", in: window)
        try assertVisible("Open Talker before enabling this binding.", in: window)
        for button in ["Open Talker", "Review keystroke access…", "Check again", "Enable 2 available bindings"] {
            try assertVisible(button, in: window, role: .button)
        }
        try assertVisible("5 · Chat", in: window)
        XCTAssertTrue(text(in: window.host).contains { $0.contains("Unavailable · skipped") })
        XCTAssertFalse(fixture.monitor.bindings.enabled)

        try await press("I checked the order. Enable app linking and pad lights.", .checkBox, in: window)
        fixture.voice.blocked = nil
        try await press("Check again", .button, in: window)
        // The same pad, order and settings have already been checked. Only the
        // availability of the action changed. A changed connection must reset it.
        XCTAssertNotNil(try control("Use this setup", .button, window.host))
        let updated = text(in: window.host)
        XCTAssertFalse(updated.contains { $0.contains("1 binding skipped") })
        XCTAssertTrue(updated.contains { $0.contains(fixture.voice.disclosure) })
        XCTAssertTrue(updated.contains { $0.contains("10 minutes") })
        fixture.monitor.receive(.link(.waiting))
        fixture.monitor.receive(.connected(2, .bluetooth, .success(fixture.layout)))
        fixture.monitor.receive(.activity(2, .layer(DailySetupFixture.layer), 0, .ready, false))
        try await window.settle()
        try await press("Review again", .button, in: window)
        XCTAssertNotNil(try control("Use keys only", .button, window.host))
        XCTAssertFalse(fixture.monitor.mappingConfirmed)
        XCTAssertFalse(fixture.monitor.bindings.enabled)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
    }

    func testMixedTransportAndCustomLinksKeepRecoveryAndApprovalReachable() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        try await bindMic(in: fixture, custom: true)
        fixture.voice.blocked = "Beckon needs permission to send keystrokes. Review access in Privacy & Security, then refresh."
        var system = ShortcutAccess.Services.isolated
        system.closedApp = { nil }
        system.canPost = { false }
        let window = OffscreenWindow(ReviewBindings(monitor: fixture.monitor, access: system, close: {}).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 528, height: 486), style: .titled)
        defer { window.close() }
        try await window.settle()
        XCTAssertLessThanOrEqual(window.host.bounds.height, 486)
        try assertVisible("Review keystroke access…", in: window)
        try assertVisible("I checked the order. Enable app linking and pad lights.", in: window)
        try assertVisible("Enable 2 available bindings", in: window)
        XCTAssertTrue(text(in: window.host).contains { $0.contains("25% limit") })
        XCTAssertTrue(text(in: window.host).contains { $0.contains("Layer preset") })
        XCTAssertFalse(fixture.monitor.mappingConfirmed)
        XCTAssertFalse(fixture.monitor.bindings.enabled)
    }

    func testNoSavedVoiceShortcutOffersAnExplicitWayBackToSetup() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        fixture.voice.count = 0
        var refreshes = 0
        var view = LayerSetupView(layout: fixture.layout, position: DailySetupFixture.layer,
                                  preferences: .constant(fixture.monitor.preferences),
                                  groups: try await fixture.choices(), bindings: fixture.monitor.bindings.picker,
                                  refresh: { refreshes += 1 }, close: { XCTFail() })
        var access = ShortcutAccess.Services.isolated
        access.closedApp = { URL(fileURLWithPath: "/Applications/Fixture Talker.app") }
        access.canPost = { true }
        view.access = access
        let window = OffscreenWindow(view.environment(\.accessibilityEnabled, true),
                                     size: .init(width: 444, height: 420))
        defer { window.close() }
        try await window.settle()
        try assertVisible("Open Talker", in: window, role: .button)
        try assertVisible(fixture.voice.emptyMessage, in: window)
        XCTAssertEqual(refreshes, 0)
        try await press("Check again", .button, in: window)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(fixture.monitor.preferences.bindings.count, 2)
        XCTAssertTrue(fixture.voice.events.isEmpty)
    }

    private func bindMic(in fixture: DailySetupFixture, custom: Bool = false) async throws {
        let groups = try await fixture.choices()
        let voice = try XCTUnwrap(groups.first { $0.id == FixtureVoice.actionID }?.options.first)
        var preferences = fixture.monitor.preferences
        preferences.setKeyLighting(.presses, for: .bluetooth, layout: fixture.layout)
        preferences.setKeyLighting(.presses, for: .usb, layout: fixture.layout)
        if custom {
            for layer in 1...5 {
                XCTAssertTrue(preferences.setApp(.unlinked, at: .init(profile: 0, layer: layer), in: fixture.layout))
            }
            preferences.setGlow(.dim, for: .bluetooth, layout: fixture.layout)
            preferences.setGlow(.saved, for: .usb, layout: fixture.layout)
        }
        XCTAssertTrue(preferences.bind(voice, to: DailySetupFixture.mic, in: fixture.layout))
        let saved = await fixture.monitor.savePreferences(preferences, revision: fixture.monitor.settingsRevision)
        XCTAssertTrue(saved)
    }

    private func matching(_ label: String, in window: OffscreenWindow<some View>,
                          role: NSAccessibility.Role?) -> [AnyObject] {
        nodes(in: window.host).filter {
            let actualRole = $0.accessibilityRole?()
            let name: String? = $0.accessibilityLabel?()
            let value: String? = actualRole == .staticText ? $0.accessibilityValue?() : nil
            return (role == nil || actualRole == role) && [name, value].contains { $0?.contains(label) == true }
        }
    }

    private func assertVisible(_ label: String, in window: OffscreenWindow<some View>,
                               role: NSAccessibility.Role? = nil,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let node = try XCTUnwrap(matching(label, in: window, role: role).first, label, file: file, line: line)
        let frame = try XCTUnwrap(node.accessibilityFrame?(), label, file: file, line: line)
        let viewport = window.window.convertToScreen(window.host.convert(window.host.bounds, to: nil)).insetBy(dx: -1, dy: -1)
        XCTAssertFalse(frame.isEmpty, label, file: file, line: line)
        XCTAssertTrue(viewport.contains(frame), "\(label) is outside the compact window: \(frame) / \(viewport)",
                      file: file, line: line)
    }
}

private extension ShortcutAccess.Services {
    static let isolated = Self(
        closedApp: { XCTFail("Unexpected discovery"); return nil },
        canPost: { XCTFail("Unexpected preflight"); return false },
        request: { XCTFail("Unexpected prompt"); return false },
        open: { _ in XCTFail("Unexpected launch") }
    )
}
