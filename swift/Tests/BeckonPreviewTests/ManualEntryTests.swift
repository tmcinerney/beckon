import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class ManualEntryTests: XCTestCase, OffscreenControls {
    func testCollapsedDestinationsCanBeInspectedAndNeverAssigned() async throws {
        let fixture = try ManualEntryFixture()
        fixture.other.unavailableCount = 64
        let window = try await fixture.window()
        defer { window.close() }
        try await window.settle()
        let last = "Assign Offline 64"
        XCTAssertFalse(text(in: window.host).contains(last))
        let toggle = "64 unavailable in Other records"
        try await press(toggle, .link, in: window)
        let item = try control(last, .button, window.host)
        XCTAssertEqual(item.isAccessibilityEnabled?(), false)
        try await press(toggle, .link, in: window)
        XCTAssertFalse(text(in: window.host).contains(last))
        XCTAssertTrue(fixture.preferences.bindings.isEmpty)
        fixture.assertOnlyDiscovery()
    }

    func testValidatedManualEntryUpdatesOnlyTheSelectedKeyInTheDraft() async throws {
        let fixture = try ManualEntryFixture()
        let neighbor = PhysicalKey(position: fixture.key.position, number: 2)
        XCTAssertTrue(fixture.preferences.bind(fixture.other.availableTarget, to: neighbor, in: fixture.layout))
        let existing = try XCTUnwrap(fixture.preferences.binding(for: neighbor))
        let window = try await fixture.window()
        defer { window.close() }
        try await window.settle()
        try await expand(in: window)
        try await enter("Release notes", inField: "Display name", in: window)
        try await enter("record-42", inField: "Record identifier", in: window)
        XCTAssertTrue(text(in: window.host).contains("Use an existing record identifier."))
        XCTAssertEqual(fixture.preferences.bindings, [existing])
        try window.captureFixture("Manual-entry-picker")

        try await press("Assign to this key", .button, in: window)
        let binding = try XCTUnwrap(fixture.preferences.binding(for: fixture.key))
        XCTAssertEqual(binding.target, fixture.provider.target(for: "record-42", label: "Release notes"))
        XCTAssertEqual(binding.id, fixture.key)
        XCTAssertEqual(binding.keys, [1])
        XCTAssertEqual(binding.trigger, .tap)
        XCTAssertEqual(fixture.preferences.binding(for: neighbor), existing)
        XCTAssertEqual(fixture.preferences.bindings.count, 2)
        XCTAssertEqual(fixture.refreshes, 1)
        fixture.assertOnlyDiscovery()
    }

    func testInvalidDisabledAndCrossProviderEntriesNeverEnterTheDraft() async throws {
        let fixture = try ManualEntryFixture()
        let window = try await fixture.window()
        defer { window.close() }
        try await window.settle()
        try await expand(in: window)
        try await enter("Release notes", inField: "Display name", in: window)
        // The last case refers to a known, otherwise runnable target owned by
        // a different provider.
        for input in ["record-42?extra", "disabled", "foreign"] {
            try await enter(input, inField: "Record identifier", in: window)
            let assign = try control("Assign to this key", .button, window.host)
            XCTAssertEqual(assign.isAccessibilityEnabled?(), false, input)
            XCTAssertTrue(fixture.preferences.bindings.isEmpty, input)
        }
        XCTAssertEqual(fixture.refreshes, 0)
        fixture.assertOnlyDiscovery()
    }

    private func expand(in window: OffscreenWindow<some View>) async throws {
        try await press("Add record", .link, in: window)
    }

    private func enter(_ value: String, inField label: String, in window: OffscreenWindow<some View>) async throws {
        let placeholder = label == "Record identifier" ? "record-123" : label
        func accessibilityField() throws -> AnyObject {
            let fields = nodes(in: window.host).filter { $0.accessibilityRole?() == .textField }
            return try XCTUnwrap(fields.first {
                $0.accessibilityLabel?() == label || $0.accessibilityPlaceholderValue?() == placeholder
            }, "Missing field: \(label). Visible labels: \(text(in: window.host))")
        }
        let node = try accessibilityField()
        XCTAssertEqual(node.isAccessibilityEnabled?(), true)
        let nativeFields = window.controls(NSTextField.self)
        let field = try XCTUnwrap(nativeFields.first { $0.placeholderString == placeholder },
                                  "Missing native field: \(label). Placeholders: \(nativeFields.map(\.placeholderString))")
        XCTAssertTrue(window.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, label)
        editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(window.window.makeFirstResponder(nil))
        try await window.settle()
        let updated = try accessibilityField()
        let fieldValue: String? = updated.accessibilityValue?()
        XCTAssertEqual(fieldValue, value)
    }
}

@MainActor
private final class ManualEntryFixture {
    let layout: InputLayout
    let key = PhysicalKey(position: .init(profile: 0, layer: 1), number: 1)
    let provider = RecordProvider(id: ActionID(rawValue: "fixture.manual")!, offerManualEntry: true)
    let other = RecordProvider(id: RecordProvider.foreignID, offerManualEntry: false)
    var preferences = PadPreferences()
    var refreshes = 0

    init() throws {
        layout = try InputLayout(
            keymap: Data(#"""
                {"profiles":[{"name":"Example","layers":[{"name":"Notes","layout":{
                  "keymap":[["SA_1","SA_2"],["KC_C","KC_V","KC_Z","KC_BSPC"],["A","B","C","D"],["E","F","G"]]}}]}]}
                """#.utf8),
            actions: Data(#"""
                {"smartActions":{
                  "SA_1":{"type":"API","name":"First","payload":{"id":"fixture.first"}},
                  "SA_2":{"type":"API","name":"Second","payload":{"id":"fixture.second"}}}}
                """#.utf8)
        )
    }

    func window() async throws -> OffscreenWindow<some View> {
        let library = ActionLibrary([provider, other])
        let catalog = try await library.discover()
        XCTAssertEqual(catalog.operations.count, 2)
        let view = ActionChoices(groups: catalog.groups, key: key,
                                 preferences: Binding(get: { self.preferences }, set: { self.preferences = $0 }),
                                 layout: layout, editable: true, title: library.title(for:),
                                 refresh: { self.refreshes += 1 })
        return OffscreenWindow(view.background(Color(white: 0.08))
            .environment(\.accessibilityEnabled, true).environment(\.colorScheme, .dark),
            size: .init(width: 316, height: 284))
    }

    func assertOnlyDiscovery(file: StaticString = #filePath, line: UInt = #line) {
        for provider in [provider, other] {
            XCTAssertEqual(provider.discoveries, 1, file: file, line: line)
            XCTAssertEqual(provider.executions, 0, file: file, line: line)
        }
    }
}

@MainActor
private final class RecordProvider: ActionProvider {
    nonisolated static let foreignID = ActionID(rawValue: "fixture.other")!
    let id: ActionID
    let offerManualEntry: Bool
    var unavailableCount = 0
    private(set) var discoveries = 0
    private(set) var executions = 0

    init(id: ActionID, offerManualEntry: Bool) {
        self.id = id
        self.offerManualEntry = offerManualEntry
    }

    var descriptor: ActionDescriptor {
        .init(id: id, name: offerManualEntry ? "Example records" : "Other records", disclosure: "",
              emptyMessage: "", manualEntry: offerManualEntry ? manualEntry : nil)
    }

    private var manualEntry: ManualActionEntry {
        ManualActionEntry(buttonTitle: "Add record", prompt: "Record identifier", placeholder: "record-123",
                          guidance: "Use an existing record identifier.") { [id] label, input in
            guard !label.isEmpty else { return nil }
            let target: ActionReference
            switch input {
            case "record-42", "disabled":
                target = .init(action: id, parameters: ["id": input, "label": label])
            case "foreign":
                target = .init(action: Self.foreignID, parameters: ["id": "existing", "label": "Existing record"])
            default:
                return nil
            }
            return ActionChoice(id: target, detail: "", state: "", help: "",
                                disabledReason: input == "disabled" ? "Record unavailable" : nil, displayTitle: label)
        }
    }

    var availableTarget: ActionReference { target(for: "existing", label: "Existing record") }

    func target(for input: String, label: String) -> ActionReference {
        ActionReference(action: id, parameters: ["id": input, "label": label])
    }

    func title(for target: ActionReference) -> String? {
        target.action == id ? target.parameters["label"] : nil
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        discoveries += 1
        let blocked = (0..<unavailableCount).map { index in
            let ref = target(for: "offline-\(index)", label: "Offline \(index + 1)")
            return AvailableAction(id: ref, detail: "", state: "", help: "", disabledReason: "Unavailable here") {
                self.executions += 1
                return .completed
            }
        }
        return [AvailableAction(id: availableTarget, detail: "", state: "", help: "") {
            self.executions += 1
            return .completed
        }] + blocked
    }
}
