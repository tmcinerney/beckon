import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class LayerAccessibilityTests: XCTestCase {
    func testLayerSensorInspectionNeedsAnExplicitCycleAndWaitsForConfirmation() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let window = try await makeWindow(fixture)
        defer { window.close() }
        XCTAssertTrue(try button("Layer sensor", in: window.host).accessibilityPerformPress?() == true)
        try await window.settle()
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        try window.captureFixture("Layer-sensor")
        XCTAssertTrue(try button("Cycle pad to Editing", in: window.host).accessibilityPerformPress?() == true)
        try await window.settle()
        XCTAssertEqual(fixture.feed.selections, [PreviewFixture.second])
        XCTAssertEqual(fixture.monitor.session.active, PreviewFixture.first)
        fixture.monitor.receive(.activity(1, .layer(PreviewFixture.second), 2, .ready, false))
        try await window.settle()
        XCTAssertTrue(try button("Cycle pad to Home", in: window.host).accessibilityPerformPress?() == true)
        try await window.settle()
        XCTAssertEqual(fixture.feed.selections, [PreviewFixture.second, PreviewFixture.first])
        XCTAssertEqual(fixture.monitor.session.completed, 0)
    }

    func testNoSensorSwitchForUnverifiedOrSingleLayerPreview() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let first = PreviewFixture.first
        XCTAssertNil(LayerNavigation(layout: fixture.layout, position: first, active: nil, browsing: false).cycleTarget)
        XCTAssertNil(LayerNavigation(layout: fixture.layout, position: first, active: first, browsing: true).cycleTarget)
        XCTAssertNil(LayerNavigation(layout: fixture.layout, position: first, active: PreviewFixture.second, browsing: false).cycleTarget)
        XCTAssertNil(LayerNavigation(layout: fixture.oneLayer, position: first, active: first, browsing: false).cycleTarget)
    }

    func testOnlyExplicitSwitchCanSelectTheRequestedLayer() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let window = try await makeWindow(fixture)
        defer { window.close() }

        let current = try button("1 · Home", in: window.host)
        XCTAssertEqual(current.isAccessibilitySelected?(), true)
        XCTAssertEqual(current.accessibilityLabel?(), "1 · Home")
        XCTAssertEqual(value(current), "Active on pad")
        let otherLayer = try button("2 · Editing", in: window.host)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertEqual(otherLayer.accessibilityPerformPress?(), true)
        try await window.settle()
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        let use = try button("Switch pad to Editing", in: window.host)
        XCTAssertEqual(use.accessibilityPerformPress?(), true)
        try await window.settle()
        XCTAssertEqual(fixture.feed.selections, [PreviewFixture.second])
        XCTAssertEqual(fixture.monitor.session.active, PreviewFixture.first)
    }

    func testBrowsingALayerAndInspectingTheWideCapLeaveThePadAlone() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let window = try await makeWindow(fixture)
        defer { window.close() }

        for label in ["2 · Editing", "Encoder", "Keys 11 and 12"] {
            let control = try button(label, in: window.host)
            XCTAssertEqual(control.accessibilityPerformPress?(), true)
            try await window.settle()
            XCTAssertEqual(try button("2 · Editing", in: window.host).isAccessibilitySelected?(), true)
            XCTAssertFalse(fixture.monitor.browsing)
            XCTAssertEqual(fixture.monitor.session.active, PreviewFixture.first)
        }
        let onPad = try button("1 · Home", in: window.host)
        let preview = try button("2 · Editing", in: window.host)
        XCTAssertEqual(value(onPad), "Active on pad")
        XCTAssertEqual(value(preview), "Preview only")
        XCTAssertEqual(onPad.accessibilityPerformPress?(), true)
        try await window.settle()
        XCTAssertEqual(try button("1 · Home", in: window.host).isAccessibilitySelected?(), true)
        XCTAssertEqual(fixture.monitor.displayedPosition, PreviewFixture.first)
        XCTAssertEqual(fixture.monitor.session.completed, 0)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testInspectingControlsDuringLayerReportsSendsNoLayerRequest() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let window = try await makeWindow(fixture)
        defer { window.close() }
        for (index, label) in ["Encoder", "Joystick", "Keys 11 and 12"].enumerated() {
            let position = index == 1 ? PreviewFixture.first : PreviewFixture.second
            fixture.monitor.receive(.activity(1, .layer(position), index + 1, .ready, false))
            try await window.settle()
            let control = try button(label, in: window.host)
            XCTAssertEqual(control.accessibilityPerformPress?(), true)
            try await window.settle()
            let selected = try button(label, in: window.host)
            XCTAssertEqual(selected.isAccessibilitySelected?(), true)
            XCTAssertTrue(fixture.feed.selections.isEmpty)
            XCTAssertEqual(fixture.monitor.session.active, position)
            XCTAssertEqual(fixture.monitor.session.completed, 0)
        }
    }

    func testPhysicalPressAndInspectionSelectionHaveSeparateAccessibilityStates() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 15, .ready, true))
        let controls = ControlLayoutPresentation(layer: fixture.layout[PreviewFixture.first], caps: [])
        let keypad = KeypadView(session: monitor.session, position: PreviewFixture.first,
                                selection: .constant(.key(2)), controls: controls)
        let window = OffscreenWindow(keypad.environment(\.accessibilityEnabled, true),
                                     size: .init(width: 400, height: 400), style: .titled)
        defer { window.close() }
        try await window.settle()

        let down = try button("Key 1", in: window.host)
        let selected = try button("Key 2", in: window.host)
        XCTAssertEqual(down.isAccessibilitySelected?(), false)
        XCTAssertEqual(value(down), controls[.key(1)].name + ", Pressed")
        XCTAssertEqual(selected.isAccessibilitySelected?(), true)
        XCTAssertEqual(value(selected), controls[.key(2)].name)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    private func makeWindow(_ fixture: PreviewFixture) async throws -> OffscreenWindow<some View> {
        await fixture.monitor.loadPreferences()
        fixture.monitor.start()
        fixture.connect(1)
        let view = PreviewWindow(monitor: fixture.monitor).environment(\.accessibilityEnabled, true)
        let window = OffscreenWindow(view, size: .init(width: 778, height: 576), style: .titled)
        try await window.settle()
        return window
    }

    // SwiftUI exposes the AppKit accessibility selectors even on nodes without formal protocol conformance.
    private func value(_ button: AnyObject) -> String? { button.accessibilityValue?() }

    private func button(_ label: String, in host: NSView) throws -> AnyObject {
        let buttons = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }.filter {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label
        }
        XCTAssertEqual(buttons.count, 1, label)
        return try XCTUnwrap(buttons.first, label)
    }
}
