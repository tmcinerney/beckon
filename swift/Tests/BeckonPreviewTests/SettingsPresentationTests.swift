import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class SettingsPresentationTests: XCTestCase, OffscreenControls {
    func testInspectorGroupsControlsByScopeWithoutSwitchingThePad() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let window = OffscreenWindow(PreviewWindow(monitor: fixture.monitor)
            .environment(\.accessibilityEnabled, true), size: .init(width: 932, height: 675))
        defer { window.close() }
        let original = fixture.monitor.session.active
        try await window.pick("Layer")
        let layer = text(in: window.host)
        XCTAssertTrue(layer.contains("Edit app link"))
        XCTAssertTrue(layer.contains("Reset preview"))
        XCTAssertFalse(layer.contains("Edit layout…"))
        try window.captureFixture("Layer-inspector")
        try await window.pick("Device")
        let device = text(in: window.host)
        for label in ["Keycaps", "Lighting and power", "Integrations"] {
            XCTAssertTrue(device.contains(label), label)
        }
        XCTAssertFalse(device.contains("Edit app link"))
        try window.captureFixture("Device-inspector")
        try await press("Key 3", .button, in: window)
        XCTAssertTrue(text(in: window.host).contains("Edit binding for key 3"))
        XCTAssertFalse(text(in: window.host).contains("Device settings"))
        XCTAssertEqual(fixture.monitor.session.active, original)
        XCTAssertFalse(fixture.monitor.editing)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
    }

    func testAssignAndCancelStayInThePadWindow() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(3))
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 590), style: .titled)
        defer { window.close() }
        window.window.setFrameOrigin(.init(x: -12000, y: -12000))
        window.window.alphaValue = 0
        window.window.orderBack(nil)
        try await window.settle()
        let proposed = fixture.rex.destinations[2]
        for _ in 0..<2 {
            try await press("Edit binding for key 3", .button, in: window)
            XCTAssertTrue(monitor.editing)
            XCTAssertNil(window.window.attachedSheet)
            window.window.recalculateKeyViewLoop()
            try await press("Assign \(proposed.title)", .button, in: window)
            try window.captureFixture("assign-in-window")
            XCTAssertNotNil(try control("Remove binding for Key 3", .button, window.host))
            try await window.pick("Double tap")
            try await window.pick("Key light")
            XCTAssertNil(window.window.attachedSheet)
            XCTAssertEqual(window.controls(NSColorWell.self).count, 1)
            try window.captureFixture("key-light-in-window")
            try await window.pick("Action")
            let gestures = try window.segmentedControl(named: "Double tap")
            XCTAssertEqual(gestures.label(forSegment: gestures.selectedSegment), "Double tap")
            try await press("Cancel", .button, in: window)
            XCTAssertFalse(monitor.editing)
            XCTAssertFalse(monitor.preferences.bindings.contains { $0.target == proposed.reference })
        }
        XCTAssertTrue(fixture.rex.focused.isEmpty)
    }
}
