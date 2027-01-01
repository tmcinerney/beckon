import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class CopyBindingsTests: XCTestCase {
    private let source = LayerPosition(profile: 0, layer: 1)
    private let destination = LayerPosition(profile: 0, layer: 2)

    func testCopiesSelectedKeysAndHoldGesturesWithoutTouchingSourceOrOtherBindings() async throws {
        let layout = try makeLayout()
        let docs = CopyChoices(id: "copy.documents", names: ["Source notes", "Existing notes"])
        let shortcut = CopyChoices(id: "copy.shortcut", names: ["Local shortcut"], trigger: .hold)
        let groups = try await ActionLibrary([docs, shortcut]).discover().groups
        let choices = groups.flatMap(\.options)
        let notes = try XCTUnwrap(choices.first { $0.id == docs.reference("Source notes") })
        let previous = try XCTUnwrap(choices.first { $0.id == docs.reference("Existing notes") })
        let hold = try XCTUnwrap(choices.first { $0.id == shortcut.reference("Local shortcut") })

        var draft = PadPreferences.initial
        XCTAssertTrue(draft.bind(notes, to: key(1, on: source), in: layout))
        XCTAssertTrue(draft.bind(hold, to: key(11, on: source), in: layout))
        XCTAssertTrue(draft.bind(docs.reference("Missing document"), to: key(2, on: source), in: layout))
        XCTAssertTrue(draft.bind(previous, to: key(1, on: destination), in: layout))
        XCTAssertTrue(draft.bind(previous, to: key(7, on: destination), in: layout))
        let plan = LayerBindingCopy(source: source, destination: destination, layout: layout, preferences: draft, groups: groups)
        let rows = Dictionary(uniqueKeysWithValues: plan.rows.map { ($0.id.number, $0.disposition) })
        XCTAssertEqual(rows[1], .replace(try XCTUnwrap(draft.binding(for: key(1, on: destination)))))
        XCTAssertEqual(rows[2], .skip("This action is unavailable on this Mac."))
        XCTAssertEqual(rows[11], .add)
        let keys = Set([1, 2, 11].map { key($0, on: source) })
        XCTAssertNil(plan.applying(keys, replaceExisting: false, layout: layout, to: draft))
        let added = try XCTUnwrap(plan.applying(Set([key(2, on: source), key(11, on: source)]),
                                               replaceExisting: false, layout: layout, to: draft))
        XCTAssertEqual(added.binding(for: key(1, on: destination))?.target, previous.id)
        XCTAssertNil(added.binding(for: key(2, on: destination)))

        let result = try XCTUnwrap(plan.applying(keys, replaceExisting: true, layout: layout, to: draft))
        XCTAssertEqual(result.binding(for: key(1, on: destination))?.target, notes.id)
        XCTAssertNil(result.binding(for: key(2, on: destination)))
        XCTAssertEqual(result.binding(for: key(12, on: destination))?.keys, [11, 12])
        XCTAssertEqual(result.binding(for: key(11, on: destination))?.trigger, .hold)
        XCTAssertEqual(result.binding(for: key(7, on: destination)), draft.binding(for: key(7, on: destination)))
        XCTAssertEqual(result.bindings.filter { $0.id.position == source },
                       draft.bindings.filter { $0.id.position == source })
        var stale = draft
        stale.remove(try XCTUnwrap(stale.binding(for: key(1, on: destination))))
        XCTAssertNil(plan.applying(keys, replaceExisting: true, layout: layout, to: stale))
        XCTAssertTrue(docs.performed.isEmpty)
        XCTAssertTrue(shortcut.performed.isEmpty)
    }

    func testIneligibleDestinationAndOverlappingCapAreSkipped() async throws {
        let provider = CopyChoices(id: "copy.targets", names: ["Target"])
        let groups = try await ActionLibrary([provider]).discover().groups
        let choice = try XCTUnwrap(groups.first?.options.first)
        let invalidDestination = try makeLayout(destinationHalfIsMapped: false)
        var draft = PadPreferences.initial
        XCTAssertTrue(draft.bind(choice, to: key(11, on: source), in: invalidDestination))
        let ineligible = LayerBindingCopy(source: source, destination: destination, layout: invalidDestination,
                                          preferences: draft, groups: groups)
        XCTAssertEqual(ineligible.rows.first?.disposition, .skip("A destination key has no independent API signal."))
        XCTAssertNil(ineligible.applying([key(11, on: source)], replaceExisting: true, layout: invalidDestination, to: draft))

        let validLayout = try makeLayout()
        var overlap = PadPreferences()
        XCTAssertTrue(overlap.bind(choice, to: key(11, on: destination), in: validLayout))
        XCTAssertTrue(overlap.setWide(try XCTUnwrap(KeyPair(11, 12)), enabled: true))
        XCTAssertTrue(overlap.bind(choice, to: key(11, on: source), in: validLayout))
        let conflict = LayerBindingCopy(source: source, destination: destination, layout: validLayout,
                                        preferences: overlap, groups: groups)
        XCTAssertEqual(conflict.rows.first?.disposition,
                       .skip("A different destination key group overlaps this binding. Resolve the cap layout first."))
        XCTAssertNil(conflict.applying([key(11, on: source)], replaceExisting: true, layout: validLayout, to: overlap))
        let unsupported = LayerPosition(profile: 0, layer: 7)
        XCTAssertNotNil(validLayout[unsupported])
        XCTAssertTrue(LayerBindingCopy(source: source, destination: unsupported, layout: validLayout,
                                       preferences: overlap, groups: groups).rows.isEmpty)
        XCTAssertTrue(provider.performed.isEmpty)
    }

    func testOffscreenCopyReviewRequiresAnExplicitReplacementDecision() async throws {
        let layout = try makeLayout()
        let provider = CopyChoices(id: "copy.documents", names: ["New notes", "Current notes"])
        let library = ActionLibrary([provider])
        let groups = try await library.discover().groups
        var draft = PadPreferences.initial
        XCTAssertTrue(draft.bind(provider.reference("New notes"), to: key(1, on: source), in: layout))
        XCTAssertTrue(draft.bind(provider.reference("Current notes"), to: key(1, on: destination), in: layout))
        let original = draft
        var closed = false
        let review = CopyBindingsReview(layout: layout, destination: destination,
                                        preferences: Binding(get: { draft }, set: { draft = $0 }),
                                        groups: groups, source: source, title: { library.title(for: $0) }) {
            closed = true
        }
        let window = OffscreenWindow(review.environment(\.accessibilityEnabled, true),
                                     size: .init(width: 430, height: 375), style: .titled)
        defer { window.close() }
        try await window.settle()

        let row = try control("Copy Key 1 · Tap, New notes, Replaces Current notes · Tap",
                              role: .checkBox, inside: window.host)
        XCTAssertEqual(row.accessibilityPerformPress?(), true)
        try await window.settle()
        let apply = try control("Copy to Draft", role: .button, inside: window.host)
        XCTAssertEqual(apply.isAccessibilityEnabled?(), false)
        XCTAssertEqual(draft, original)

        let consent = try control("Replace selected existing bindings", role: .checkBox, inside: window.host)
        XCTAssertEqual(consent.accessibilityPerformPress?(), true)
        try await window.settle()
        let enabled = try control("Copy to Draft", role: .button, inside: window.host)
        XCTAssertEqual(enabled.isAccessibilityEnabled?(), true)
        XCTAssertEqual(enabled.accessibilityPerformPress?(), true)
        XCTAssertTrue(closed)
        XCTAssertEqual(draft.binding(for: key(1, on: destination))?.target, provider.reference("New notes"))
        XCTAssertEqual(draft.binding(for: key(1, on: source)), original.binding(for: key(1, on: source)))
        XCTAssertTrue(provider.performed.isEmpty)
    }

    private func key(_ number: Int, on position: LayerPosition) -> PhysicalKey {
        PhysicalKey(position: position, number: number)
    }

    private func makeLayout(destinationHalfIsMapped: Bool = true) throws -> InputLayout {
        func layer(_ number: Int, half: String) -> String {
            """
            {"name":"Layer \(number)","layout":{"keymap":[["SA_1","SA_2"],["C","D","E","F"],
              ["SA_3","H","I","J"],["SA_4","\(half)","M"]]}}
            """
        }
        let saved = (1...7).map { number in
            layer(number, half: number == 2 && !destinationHalfIsMapped ? "KC_NONE" : "SA_5")
        }.joined(separator: ",")
        let actions = (1...5).map { #""SA_\#($0)":{"type":"API","name":"Signal \#($0)","payload":{"id":"signal.\#($0)"}}"# }
            .joined(separator: ",")
        return try InputLayout(keymap: Data(#"{"profiles":[{"name":"Copy fixture","layers":[\#(saved)]}]}"#.utf8),
                               actions: Data(#"{"smartActions":{\#(actions)}}"#.utf8))
    }

    private func control(_ label: String, role: NSAccessibility.Role, inside host: NSView) throws -> AnyObject {
        func search(_ node: AnyObject, depth: Int) -> [AnyObject] {
            if node.accessibilityRole?() == role && node.accessibilityLabel?() == label { return [node] }
            guard depth < 8 else { return [] }
            return (node.accessibilityChildren?() ?? []).flatMap { search($0 as AnyObject, depth: depth + 1) }
        }
        let matches = search(host, depth: 0)
        XCTAssertEqual(matches.count, 1, label)
        return try XCTUnwrap(matches.first, label)
    }
}

@MainActor
private final class CopyChoices: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, trigger: trigger)
    }
    let id: ActionID
    let trigger: ActionTrigger
    let name = "Local copy test"
    let disclosure = ""
    let emptyMessage = "No targets"
    let names: [String]
    private(set) var performed = [String]()

    init(id: String, names: [String], trigger: ActionTrigger = .tap) {
        self.id = ActionID(rawValue: id)!
        self.names = names
        self.trigger = trigger
    }

    func reference(_ name: String) -> ActionReference {
        .init(action: id, parameters: ["name": name])
    }

    func title(for target: ActionReference) -> String? { names.first { reference($0) == target } }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        names.map { name in
            switch trigger {
            case .tap:
                AvailableAction(id: reference(name), detail: name, state: "Ready", help: name) {
                    self.performed.append(name)
                    return .completed
                }
            case .hold:
                AvailableAction(id: reference(name), detail: name, state: "Ready", help: name, beginHold: {
                    self.performed.append(name)
                    return {}
                })
            }
        }
    }
}
