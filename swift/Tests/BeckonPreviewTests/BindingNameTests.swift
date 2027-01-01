import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class BindingNameTests: XCTestCase, OffscreenControls {
    private func value(_ label: String, in view: NSView) throws -> String {
        let button = try control(label, .button, view)
        let value: String? = button.accessibilityValue?()
        return try XCTUnwrap(value)
    }

    func testPickerAnnouncesOnlyOtherAssignmentsOnThisLayerAndDoesNotFocus() async throws {
        let rex = PreviewRex(programs: ["antigravity", "claude-code", "omp"])
        let fixture = try await DailySetupFixture(rex: rex)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let sheet = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(3))
            .environment(\.accessibilityEnabled, true).environment(\.colorScheme, .dark),
                                    size: .init(width: 778, height: 576))
        defer { sheet.close() }
        try await sheet.settle()
        try await press("Edit binding for key 3", .button, in: sheet)
        try await waitForControl("Assign Antigravity", .button, in: sheet)
        try sheet.captureFixture("Agent-picker")
        let first = try value("Assign Antigravity", in: sheet.host)
        XCTAssertTrue(first.contains("Already on Key 1"), first)
        XCTAssertTrue(first.contains("Development"))
        XCTAssertTrue(first.contains("Done"))
        XCTAssertTrue(try value("Assign Claude Code", in: sheet.host).contains("Already on Key 2"))
        XCTAssertFalse(try value("Assign Oh My Pi", in: sheet.host).contains("Already on"))
        XCTAssertFalse(text(in: sheet.host).contains("Edit Key 1"))
        try await press("Cancel", .button, in: sheet)
        try await press("Key 1", .button, in: sheet)
        try await press("Edit binding for key 1", .button, in: sheet)
        try await waitForControl("Assign Antigravity", .button, in: sheet)
        XCTAssertFalse(try value("Assign Antigravity", in: sheet.host).contains("Already on"))
        try await press("Cancel", .button, in: sheet)
        XCTAssertEqual(try fixture.base.store.load().preferences.bindings.count, 2)
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
    }

    func testHomeShowsSavedAppAndWarnsAboutSharedSignalsWithoutInventingAnOverride() async throws {
        let map = Data(#"""
            {"profiles":[{"name":"Default","layers":[{"name":"Home","layout":{"keymap":[
              ["SA_24","KC_TAB"],["KC_VOLU","KC_VOLD","KC_MUTE","KC_ESC"],
              ["SA_7","KC_ENT","KC_UP","KC_DOWN"],["SA_23","SA_24","KC_SPACE"]]}}]}]}
            """#.utf8)
        let actions = Data(#"""
            {"smartActions":{
              "SA_7":{"type":"APP_STEP","name":"Home · Browser","payload":{"name":"Safari","path":"/Applications/Safari.app"}},
              "SA_23":{"type":"API","name":"Mic left","payload":{"id":"test.mic.left"}},
              "SA_24":{"type":"API","name":"Mic right","payload":{"id":"test.mic.right"}}}}
            """#.utf8)
        let layout = try InputLayout(keymap: map, actions: actions)
        let layer = PreviewFixture.first
        let fixture = try PreviewFixture(rex: PreviewRex())
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(layer), 0, .ready, false))
        let sheet = OffscreenWindow(PreviewWindow(monitor: monitor)
            .environment(\.accessibilityEnabled, true).environment(\.colorScheme, .dark),
                                    size: .init(width: 778, height: 576))
        defer { sheet.close() }
        try await sheet.settle()
        try sheet.captureFixture("Shared-signal")
        XCTAssertLessThanOrEqual(sheet.host.bounds.width, 778)
        XCTAssertTrue(try value("Key 1", in: sheet.host).contains("Mic right"))
        XCTAssertTrue(try value("Key 2", in: sheet.host).contains("Tab"))
        XCTAssertTrue(try value("Key 3", in: sheet.host).contains("Volume up"))
        XCTAssertTrue(try value("Key 7", in: sheet.host).contains("Open Safari"))
        let shared = text(in: sheet.host)
        XCTAssertTrue(shared.contains { $0.contains("same signal") && $0.contains("12") })
        XCTAssertFalse(shared.contains { $0.contains("SA_24") || $0.hasPrefix("Assign ") })
        try await press("Key 7", .button, in: sheet)
        try sheet.captureFixture("Saved-app")
        XCTAssertTrue(text(in: sheet.host).contains { $0.contains("Open Safari") })
        XCTAssertFalse(text(in: sheet.host).contains { $0.hasPrefix("Assign ") })
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }
}
