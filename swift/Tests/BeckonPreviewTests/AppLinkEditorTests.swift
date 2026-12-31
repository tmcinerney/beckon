import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class AppLinkEditorTests: XCTestCase, OffscreenControls {
    func testInlineOverrideCancelSaveAndRestoreAffectOnlyTheViewedLayer() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let initial = monitor.preferences
        let position = DailySetupFixture.layer
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        let visibility = PreviewVisibility()
        let window = OffscreenWindow(PreviewWindow(monitor: monitor, visibility: visibility)
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 576), style: .titled)
        defer { window.close() }

        try await window.pick("Layer")
        try window.captureFixture("Layer-inspector-compact")
        try await press("Edit app link", .button, in: window)
        func popup() throws -> NSPopUpButton {
            let controls = window.controls(NSPopUpButton.self).filter {
                $0.accessibilityLabel()?.hasPrefix("Linked app for layer 2, Rex") == true
            }
            XCTAssertEqual(controls.count, 1)
            return try XCTUnwrap(controls.first)
        }
        func choose(_ item: String) async throws {
            let button = try popup()
            let i = try XCTUnwrap(button.itemTitles.firstIndex { $0.hasPrefix(item) })
            button.selectItem(at: i)
            XCTAssertTrue(button.sendAction(try XCTUnwrap(button.action), to: try XCTUnwrap(button.target)))
            try await window.settle()
        }
        XCTAssertEqual(try popup().titleOfSelectedItem, "Input · Rex")
        XCTAssertTrue(window.host.bounds.contains(try popup().convert(popup().bounds, to: window.host)))
        XCTAssertFalse(try window.segmentedControl(named: "Layer").isEnabled)
        XCTAssertFalse(text(in: window.host).contains("Focus delay"))
        XCTAssertTrue(text(in: window.host).contains("Previous layer"))
        try await choose("Editor ·")
        try await choose("No app")
        XCTAssertTrue(visibility.hasUnsavedChanges)
        XCTAssertEqual(try fixture.base.store.load().preferences, initial)
        try await press("Cancel", .button, in: window)
        XCTAssertFalse(visibility.hasUnsavedChanges)
        XCTAssertTrue(monitor.mappingConfirmed)

        try await press("Edit app link", .button, in: window)
        XCTAssertEqual(try popup().titleOfSelectedItem, "Input · Rex")
        try await choose("Notes ·")
        try window.captureFixture("Layer-app-link-compact")
        try await submitSettings(.saveAndReview, in: window, monitor: monitor)
        XCTAssertTrue(monitor.recovery.reviewing)
        try await press("Cancel", .button, in: window)
        let saved = try fixture.base.store.load().preferences
        XCTAssertFalse(monitor.editing)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertEqual(monitor.preferences, saved)
        var expected = initial
        XCTAssertTrue(expected.setApp(saved.appChoice(at: position), at: position, in: fixture.layout))
        XCTAssertEqual(saved, expected)
        XCTAssertEqual(LayerAppLinks(fixture.layout, profile: 0, preferences: saved).name(at: position), "Notes")
        let labels = text(in: window.host)
        XCTAssertTrue(labels.contains { $0.contains("Linked on this Mac") && $0.contains("Notes") }, "\(labels)")
        XCTAssertTrue(labels.contains { $0.contains("In Input") && $0.contains("Rex") }, "\(labels)")

        try await press("Edit app link", .button, in: window)
        try await choose("Input ·")
        try await submitSettings(.saveAndReview, in: window, monitor: monitor)
        XCTAssertTrue(monitor.recovery.reviewing)
        try await press("Cancel", .button, in: window)
        XCTAssertEqual(try fixture.base.store.load().preferences, initial)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
    }

    func testLayerToolsAndDeviceSwitchingRemainBoundedInAWideWindow() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = OffscreenWindow(PreviewWindow(monitor: monitor)
            .environment(\.accessibilityEnabled, true), size: .init(width: 1380, height: 720), style: .titled)
        defer { window.close() }
        try await window.pick("Layer")
        try await press("Layer tools…", .button, in: window)
        let labels = text(in: window.host)
        for action in ["Quick setup…", "Copy from layer…", "Paste binding request…"] {
            XCTAssertTrue(labels.contains(action), "\(action) missing in \(labels)")
        }
        XCTAssertFalse(labels.contains { $0.hasPrefix("Edit Key ") })
        try window.captureFixture("Layer-tools-wide")
        try await press("Paste binding request…", .button, in: window)
        XCTAssertTrue(text(in: window.host).contains("Paste binding request"))
        try await press("Back", .button, in: window)
        try await press("Cancel", .button, in: window)
        try await window.pick("Device")
        try await press("App switching", .button, in: window)
        XCTAssertTrue(text(in: window.host).contains("Applies across all layers on this Mac."))
        let controls = window.controls(NSSwitch.self)
        XCTAssertEqual(controls.count, 2)
        for control in controls {
            let frame = control.convert(control.bounds, to: window.host)
            XCTAssertGreaterThan(frame.minX, 250)
            XCTAssertLessThan(frame.maxX, 1130)
        }
        try window.captureFixture("Device-app-switching-wide")
        try await press("I checked this layer order against the pad", .checkBox, in: window)
        try await submitSettings(.save, in: window, monitor: monitor)
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
    }

    func testDuplicateOverrideWarnsAndUnlinkingABrowsedLayerLeavesActiveLayerAlone() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let active = DailySetupFixture.layer
        let browsed = LayerPosition(profile: active.profile, layer: active.layer + 1)
        let window = OffscreenWindow(PreviewWindow(monitor: monitor)
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 576))
        defer { window.close() }

        func choose(_ item: String) async throws {
            let button = try XCTUnwrap(window.controls(NSPopUpButton.self).first {
                $0.accessibilityLabel()?.hasPrefix("Linked app for layer") == true
            })
            let i = try XCTUnwrap(button.itemTitles.firstIndex { $0.hasPrefix(item) })
            button.selectItem(at: i)
            XCTAssertTrue(button.sendAction(try XCTUnwrap(button.action), to: try XCTUnwrap(button.target)))
            try await window.settle()
        }
        try await window.pick("Layer")
        try await press("Edit app link", .button, in: window)
        try await choose("Notes ·")
        try await submitSettings(.saveAndReview, in: window, monitor: monitor)
        XCTAssertTrue(monitor.recovery.reviewing)
        try await press("Cancel", .button, in: window)
        let before = monitor.preferences
        try await press("Next layer", .button, in: window)
        try await press("Edit app link", .button, in: window)
        try await choose("Notes ·")
        XCTAssertTrue(text(in: window.host).contains { $0.contains("Duplicate links are skipped") })
        XCTAssertEqual(try fixture.base.store.load().preferences, before)
        try await choose("No app")
        XCTAssertFalse(text(in: window.host).contains { $0.contains("Duplicate links are skipped") })
        try await submitSettings(.saveAndReview, in: window, monitor: monitor)
        XCTAssertTrue(monitor.recovery.reviewing)
        try await press("Cancel", .button, in: window)
        let saved = try fixture.base.store.load().preferences
        XCTAssertEqual(saved.appChoice(at: active), before.appChoice(at: active))
        XCTAssertEqual(saved.appChoice(at: browsed), .unlinked)
        XCTAssertEqual(monitor.session.active, active)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
    }
}
