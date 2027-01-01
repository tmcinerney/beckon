import AppActivation
import AppKit
import BeckonActions
import RexFocus
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class IntegrationSettingsTests: XCTestCase, OffscreenControls {
    private func monitor(_ fixture: PreviewFixture, _ rex: PreviewRex) async -> PadMonitor {
        let entry = RexActions.integration
        let optional = Integration(id: entry.id, name: entry.name, summary: entry.summary, actions: entry.actions) {
            [RexActions(rex)]
        }
        let monitor = PadMonitor(store: fixture.store, integrations: [optional]) { _ in fixture.feed }
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(fixture.layout)))
        monitor.receive(.activity(1, .layer(PreviewFixture.first), 0, .ready, false))
        monitor.openSettings()
        return monitor
    }

    private func panel(_ monitor: PadMonitor) -> OffscreenWindow<some View> {
        OffscreenWindow(PadSettings(monitor: monitor, position: PreviewFixture.first, key: 1, page: .integrations)
            .environment(\.accessibilityEnabled, true), size: .init(width: 640, height: 440))
    }

    func testOptInSavesLocallyAndMakesAgentAvailableInKeyInspector() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let rex = PreviewRex()
        let monitor = await monitor(fixture, rex)
        defer { monitor.stop() }
        let window = panel(monitor)
        defer { window.close() }
        try await window.settle()
        let header = try window.segmentedControl(named: "Integrations")
        XCTAssertEqual(header.segmentCount, 4)
        XCTAssertLessThanOrEqual(header.convert(header.bounds, to: window.host).maxX, 640)
        XCTAssertNotNil(try control("Add Preset…", .button, window.host))
        try await press("Enable Rex", .checkBox, in: window)
        try window.captureFixture("Integrations")
        let destination = rex.destinations[0]
        XCTAssertFalse(monitor.integrationSettings.includes(RexActions.integration))
        XCTAssertEqual(monitor.bindings.title(for: destination.reference), "Rex · Off")
        XCTAssertTrue(monitor.preferences.bindings.isEmpty)
        XCTAssertFalse(try fixture.store.load().exists)
        try await submitSettings(.save, in: window, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        XCTAssertTrue(monitor.integrationSettings.includes(RexActions.integration))
        XCTAssertFalse(try fixture.store.load().exists)
        let preview = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                      size: .init(width: 778, height: 576))
        defer { preview.close() }
        try await preview.settle()
        try await press("Edit binding for key 1", .button, in: preview)
        try await press("Assign \(destination.title)", .button, in: preview)
        XCTAssertTrue(monitor.preferences.bindings.isEmpty)
        try await submitSettings(.saveAndReview, in: preview, monitor: monitor)
        try await press("Cancel", .button, in: preview)
        XCTAssertEqual(monitor.preferences.bindings.first?.target, destination.reference)
        XCTAssertEqual(try fixture.store.load().preferences, monitor.preferences)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(rex.focused.isEmpty)
    }

    func testRevertingOrCancellingDiscardsChangesAndLocalSaveNeverWritesDotfiles() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = await monitor(fixture, PreviewRex())
        defer { monitor.stop() }
        let first = panel(monitor)
        defer { first.close() }
        try await first.settle()
        try await press("Enable Rex", .checkBox, in: first)
        try await press("Revert Changes", .link, in: first)
        XCTAssertEqual(try control("Save", .button, first.host).isAccessibilityEnabled?(), false)
        try await press("Enable Rex", .checkBox, in: first)
        try await press("Cancel", .button, in: first)
        XCTAssertFalse(monitor.editing)
        XCTAssertEqual(monitor.integrationSettings, .init())
        monitor.openSettings()
        let second = panel(monitor)
        defer { second.close() }
        try await second.settle()
        try await press("Enable Rex", .checkBox, in: second)
        try await submitSettings(.save, in: second, monitor: monitor)
        XCTAssertTrue(monitor.integrationSettings.includes(RexActions.integration))
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertFalse(monitor.bindings.enabled)
    }

    func testPresetReviewShowsActualApplicationAndAllChordsBeforeAddingToDraft() async throws {
        let json = """
            {"version":1,"id":"preset.example.writer","name":"Writing tools","bundleID":"com.apple.TextEdit",
             "actions":[{"title":"Find","shortcut":"⌘F"},{"title":"New document","shortcut":"⌘N"}]}
            """
        let preset = try ShortcutPreset.read(Data(json.utf8))
        var requested = false
        let window = OffscreenWindow(PresetReview(preset: preset, cancel: { XCTFail() }, add: { requested = true })
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
            size: .init(width: 410, height: 340))
        defer { window.close() }
        try await window.settle()
        let labels = text(in: window.host)
        for text in ["Writing tools", "com.apple.TextEdit", "Find", "⌘F", "⌘N"] {
            XCTAssertTrue(labels.contains(text), "\(text) missing in \(labels)")
        }
        try window.captureFixture("Preset-review")
        XCTAssertFalse(requested)
        try await press("Add to Draft", .button, in: window)
        XCTAssertTrue(requested)
    }
}
