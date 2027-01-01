import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class ProposalEditorTests: XCTestCase, OffscreenControls {
    func testNativePasteReviewAndAddOnlyUpdateTheDraft() async throws {
        let fixture = try EditorFixture()
        let window = fixture.window()
        defer { window.close() }
        try await window.settle()

        let review = try control("Review request", .button, window.host)
        XCTAssertEqual(review.isAccessibilityEnabled?(), false)
        try await enter(fixture.request, in: window)
        try await press("Review request", .button, in: window)
        XCTAssertTrue(fixture.preferences.bindings.isEmpty)
        XCTAssertEqual(fixture.provider.requests, [[fixture.provider.target]])
        XCTAssertTrue(fixture.unrelated.requests.isEmpty)
        let summary = text(in: window.host).joined(separator: " ")
        for label in ["Review binding request", "Example agent", "Sample integration", "Sample profile", "Sample layer", "Save"] {
            XCTAssertTrue(summary.contains(label), label)
        }

        try await press("Add to draft", .button, in: window)
        let pin = try XCTUnwrap(fixture.preferences.bindings.first)
        XCTAssertEqual(pin.target, fixture.provider.target)
        XCTAssertEqual(pin.id, PhysicalKey(position: fixture.position, number: 1))
        XCTAssertEqual(fixture.closeCount, 1)
        XCTAssertEqual(fixture.provider.requests, [[fixture.provider.target], [fixture.provider.target]])
        XCTAssertTrue(fixture.unrelated.requests.isEmpty)
    }

    func testNativeReviewRemainsInertWhenTheAgentGoesAway() async throws {
        let fixture = try EditorFixture()
        let window = fixture.window()
        defer { window.close() }
        try await window.settle()
        try await enter(fixture.request, in: window)
        try await press("Review request", .button, in: window)
        fixture.provider.available = false
        try await press("Add to draft", .button, in: window)

        XCTAssertTrue(fixture.preferences.bindings.isEmpty)
        XCTAssertEqual(fixture.closeCount, 0)
        XCTAssertEqual(fixture.provider.requests.count, 2)
        let message = BindingProposal.Problem.unavailableAction.localizedDescription
        XCTAssertTrue(text(in: window.host).joined(separator: " ").contains(message))
    }

    func testNativeInvalidRequestAndBackDuringDiscoveryNeverCreateDraft() async throws {
        let fixture = try EditorFixture()
        let window = fixture.window()
        defer { window.close() }
        try await window.settle()
        try await enter(#"{"version":1,"command":"fixture"}"#, in: window)
        try await press("Review request", .button, in: window)
        XCTAssertTrue(fixture.provider.requests.isEmpty)
        let message = BindingProposal.Problem.invalidDocument.localizedDescription
        XCTAssertTrue(text(in: window.host).joined(separator: " ").contains(message))

        fixture.provider.suspend = true
        try await enter(fixture.request, in: window)
        try await press("Review request", .button, in: window)
        XCTAssertEqual(fixture.provider.requests.count, 1)
        try await press("Back", .button, in: window)
        fixture.provider.resume()
        try await window.settle()

        XCTAssertTrue(fixture.preferences.bindings.isEmpty)
        XCTAssertEqual(fixture.closeCount, 1)
        XCTAssertFalse(text(in: window.host).contains("Add to draft"))
    }

    private func enter(_ input: String, in window: OffscreenWindow<some View>) async throws {
        let editor = try XCTUnwrap(window.controls(NSTextView.self).first)
        editor.insertText(input, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await window.settle()
    }
}

@MainActor
private final class EditorFixture {
    let position = LayerPosition(profile: 0, layer: 1)
    let layout: InputLayout
    let provider = ProposalEditorProvider(id: ActionID(rawValue: "fixture.agent")!)
    let unrelated = ProposalEditorProvider(id: ActionID(rawValue: "fixture.unrelated")!)
    var preferences = PadPreferences.initial
    var closeCount = 0

    let request = #"""
        {"version":1,"profile":0,"layer":1,"slot":1,
        "target":{"action":"fixture.agent","parameters":{"id":"sample:agent"}}}
        """#

    init() throws {
        layout = try InputLayout(
            keymap: Data(#"""
                {"profiles":[{"name":"Sample profile","layers":[{"name":"Sample layer","layout":{
                  "keymap":[["SA_1","KC_TAB"],["KC_C","KC_V","KC_Z","KC_BSPC"],["A","B","C","D"],["E","F","G"]]
                }}]}]}
                """#.utf8),
            actions: Data(#"{"smartActions":{"SA_1":{"type":"API","name":"Sample","payload":{"id":"test"}}}}"#.utf8)
        )
    }

    func window() -> OffscreenWindow<some View> {
        let editor = ProposalEditor(
            position: position, layout: layout, preferences: Binding(get: { self.preferences }, set: { self.preferences = $0 }),
            bindings: BindingPicker(library: ActionLibrary([provider, unrelated])),
            close: { self.closeCount += 1 }
        )
        return OffscreenWindow(editor.environment(\.accessibilityEnabled, true), size: .init(width: 600, height: 282))
    }
}

@MainActor
private final class ProposalEditorProvider: ActionProvider {
    let id: ActionID
    var available = true
    var suspend = false
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var requests: [Set<ActionReference>] = []

    init(id: ActionID) { self.id = id }

    var target: ActionReference { .init(action: id, parameters: ["id": "sample:agent"]) }
    var descriptor: ActionDescriptor {
        .init(id: id, name: "Sample integration", disclosure: "", emptyMessage: "", role: .agent)
    }

    func title(for target: ActionReference) -> String? {
        target == self.target ? "Example agent" : nil
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        requests.append(targets)
        if suspend { await withCheckedContinuation { waiting = $0 } }
        guard available else { return [] }
        return [AvailableAction(id: target, detail: "Sample workspace", state: "Idle", help: "",
                                displayTitle: "Example agent") {
            XCTFail("The editor tried to execute the proposal")
            return .completed
        }]
    }

    func resume() {
        waiting?.resume()
        waiting = nil
    }
}
