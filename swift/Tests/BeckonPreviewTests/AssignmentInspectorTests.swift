import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class AssignmentInspectorTests: XCTestCase, OffscreenControls {
    func testInputAssignmentsShowOneOwnerEvenWithMappingExpanded() async throws {
        let layer = try XCTUnwrap(controlLayout()[PreviewFixture.first])
        let controls: [Control] = [.key(2), .dial, .stick]
        let panels = HStack(alignment: .top, spacing: 0) {
            ForEach(controls, id: \.self) { control in
                let face = ControlPresentation(control, layer: layer)
                let inspection = ControlInspection(session: MonitorSession(), position: PreviewFixture.first,
                                                   presentation: face, displayedLayer: layer)
                ControlInspector(inspection: inspection, selectedSector: .constant(0), testing: false,
                                 showsPhysicalFeedback: false, canTest: false,
                                 startTest: { _ in XCTFail("Inspecting an assignment started a gesture") }) { EmptyView() }
                    .padding(18).frame(width: 348, alignment: .topLeading)
                if control != .stick { Divider() }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
        .environment(\.accessibilityEnabled, true)
        let window = OffscreenWindow(panels, size: .init(width: 1046, height: 420))
        defer { window.close() }
        try await window.settle()
        try await press("Input mapping", .disclosureTriangle, in: window)
        // The disclosure exposes its accessibility children before the slide finishes.
        try await Task.sleep(for: .milliseconds(300))
        try await window.settle()
        let labels = text(in: window.host)
        for control in controls {
            let index = try XCTUnwrap(labels.firstIndex(of: control.title))
            XCTAssertTrue(labels.dropFirst(index + 1).prefix(2).contains("Managed by Input"), "\(labels)")
        }
        XCTAssertEqual(labels.filter { $0.contains("Managed by Input") }.count, controls.count)
        XCTAssertEqual(labels.filter { $0.contains("Open Mail") }.count, 1)
        XCTAssertTrue(labels.contains { $0.contains("SA_2") })
        XCTAssertFalse(labels.contains { $0.contains("View only") || $0.contains("Read-only") })
        try window.captureFixture("Input-assignments")
    }

    func testOwnershipFollowsTheSavedControlEvenWhenPressTrackingPauses() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let layer = try XCTUnwrap(fixture.layout[PreviewFixture.first])
        for paused in [false, true] {
            let controls = ControlLayoutPresentation(layer: layer, caps: [], trackingPaused: paused)
            XCTAssertNil(controls[.key(1)].owner) // Has its own API action.
            XCTAssertEqual(controls[.key(2)].owner, .input)
            XCTAssertNil(controls[.dial].owner)
            XCTAssertNil(controls[.stick].owner)
            XCTAssertEqual(controls[.sensor].owner, .input)
        }
        let editing = try XCTUnwrap(fixture.layout[PreviewFixture.second])
        let macro = ControlPresentation(.key(11), layer: editing, pair: KeyPair(11, 12))
        XCTAssertEqual(macro.owner, .input)
        XCTAssertEqual(AssignmentOwner.forBindings([editing.keys[1]]), .integration)
        XCTAssertEqual(AssignmentOwner.forBindings([editing.keys[1], editing.keys[2]]), .mixed)
    }

    func testSelectingAuxiliaryControlsPreservesTheLastKeyAndDoesNotInventAPress() async throws {
        var preview = KeyLayoutSettings.Preview(selected: 11, position: PreviewFixture.first, neighbour: 12)
        XCTAssertEqual(preview.selection, .key(11))
        for control in [Control.dial, .stick] {
            preview.selection = control
            XCTAssertEqual(preview.selection, control)
            XCTAssertEqual(preview.selected, 11)
            XCTAssertNil(control.key(on: preview.position))
        }
        preview.selection = .sensor
        XCTAssertEqual(preview.selection, .stick)
        preview.selection = .key(4)
        XCTAssertNil(preview.auxiliary)
        XCTAssertNil(preview.neighbour)
        XCTAssertEqual(preview.selected, 4)
    }

    func testControlLabelsUseTheLayoutRatherThanAnAppName() async throws {
        let map = try controlLayout()
        let layer = try XCTUnwrap(map[PreviewFixture.first])
        XCTAssertEqual(layer.encoderBindings.first?.map(\.controlName), ["Left arrow", "Up arrow", "Toggle Cheat-Sheet"])
        XCTAssertEqual(layer.sectors.map { $0.binding?.controlName }, ["Zoom", "Unassigned", "Close", "Return"])
        XCTAssertEqual(ControlAssignments.accessibleSectorEntry(layer.sectors[0], index: 0),
                       "Sector 1, 0 degrees clockwise from the right, Zoom")
        XCTAssertEqual(ControlAssignments.accessibleSectorEntry(layer.sectors[1], index: 1),
                       "Sector 2, 90 degrees clockwise from the right, Unassigned")
        XCTAssertEqual(ControlAssignments.accessibleSectorEntry(layer.sectors[3], index: 3),
                       "Sector 4, 270 degrees clockwise from the right, Return")
    }

    func testInspectingTheSavedControlsDoesNotSelectLayersOrSaveSettings() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        let previous = try fixture.store.load()
        monitor.start()
        monitor.receive(.connected(9, .bluetooth, .success(try controlLayout())))
        monitor.receive(.activity(9, .layer(PreviewFixture.first), 1, .ready, false))
        for control in [Control.dial, .stick] {
            let window = OffscreenWindow(PreviewWindow(monitor: monitor, selection: control),
                                         size: NSSize(width: 778, height: 576))
            defer { window.close() }
            try await window.settle()
            XCTAssertFalse(window.window.isVisible)
            let panel = KeyLayoutSettings(
                session: monitor.session, preferences: .constant(monitor.preferences),
                preview: .constant(.init(selected: 5, position: PreviewFixture.first, auxiliary: control)),
                draftIsCurrent: true, settingsManaged: false,
                revert: RevertSettingsChanges(enabled: false, action: {}))
            let editor = OffscreenWindow(panel, size: NSSize(width: 638, height: 330))
            defer { editor.close() }
            try await editor.settle()
            XCTAssertFalse(editor.window.isVisible)
        }
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertEqual(try fixture.store.load(), previous)
    }

    private func controlLayout() throws -> InputLayout {
        let data = Data("""
        {"profiles":[{"name":"Custom","layers":[{"name":"Studio","layout":{
          "keymap":[["A","SA_2"],["C","D","E","F"],["G","H","I","J"],["K","L","M"]],
          "encoders":[["KC_LEFT","KC_UP","KI_CS_TOGGLE"]],
          "joystick":{"type":"RADIAL","sectors":[
            {"k":"SA_1","a1":0.875,"a2":0.125},{"k":"KC_NONE","a1":0.125,"a2":0.375},
            {"k":"KI_X","a1":0.375,"a2":0.625},{"k":"KC_ENT","a1":0.625,"a2":0.875}
          ]}}}]}]}
        """.utf8)
        let actions = Data("""
        {"smartActions":{"SA_1":{"type":"API","name":"Zoom"},"SA_2":{"type":"APP_STEP","payload":{"name":"Mail"}}}}
        """.utf8)
        return try InputLayout(keymap: data, actions: actions)
    }
}
