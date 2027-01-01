import BeckonActions
import Foundation
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

final class LayerDraftTests: XCTestCase {
    typealias F = PinnedFixture

    @MainActor
    func testRoundTripAndExplicitRemapUseOnlyPortableData() async throws {
        let layout = try Fixture.layout()
        let sourceDocument = DocumentActions.target("private-source-document")
        let localDocument = DocumentActions.target("private-local-document")
        var preferences = PadPreferences()
        XCTAssertTrue(preferences.bind(F.one.reference, to: F.first, in: layout))
        XCTAssertTrue(preferences.bind(sourceDocument, to: F.second, in: layout))
        let otherLayerSecond = PhysicalKey(position: Fixture.second, number: 2)
        XCTAssertTrue(preferences.bind(F.one.reference, to: otherLayerSecond, in: layout))

        let exported = try LayerDraft(exporting: Fixture.first, from: preferences)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(exported)
        XCTAssertEqual(String(decoding: data, as: UTF8.self),
                       #"{"entries":[{"action":"rex.focus","gesture":"tap","keys":[1]},{"action":"recording.document","gesture":"tap","keys":[2]}]}"#)
        let draft = try JSONDecoder().decode(LayerDraft.self, from: data)
        XCTAssertEqual(draft, exported)
        XCTAssertEqual(draft.entries.map(\.gesture), [.tap, .tap])

        let rex = RecordingRexClient()
        rex.available = [F.two]
        let groups = try await ActionLibrary([RexActions(rex), DocumentActions(choice: localDocument)]).discover().groups
        let options = groups.flatMap(\.options)
        let rexChoice = try XCTUnwrap(options.first { $0.id == F.two.reference })
        let documentChoice = try XCTUnwrap(options.first { $0.id == localDocument })

        let unchanged = preferences
        XCTAssertFalse(draft.remap(key: 1, to: documentChoice, on: Fixture.second, in: layout, editing: &preferences))
        XCTAssertFalse(draft.remap(key: 2, to: rexChoice, on: Fixture.second, in: layout, editing: &preferences))
        XCTAssertFalse(draft.remap(key: 3, to: rexChoice, on: Fixture.second, in: layout, editing: &preferences))
        XCTAssertEqual(preferences, unchanged)

        XCTAssertTrue(draft.remap(key: 1, to: rexChoice, on: Fixture.second, in: layout, editing: &preferences))
        XCTAssertEqual(preferences.binding(for: F.otherLayer)?.target, F.two.reference)
        XCTAssertEqual(preferences.binding(for: F.otherLayer)?.matches(layout), true)
        XCTAssertEqual(preferences.binding(for: otherLayerSecond), unchanged.binding(for: otherLayerSecond))

        XCTAssertTrue(draft.remap(key: 2, to: documentChoice, on: Fixture.second, in: layout, editing: &preferences))
        XCTAssertEqual(preferences.binding(for: otherLayerSecond)?.target, localDocument)
        XCTAssertEqual(preferences.binding(for: F.first), unchanged.binding(for: F.first))
        XCTAssertEqual(preferences.binding(for: F.second), unchanged.binding(for: F.second))
        XCTAssertTrue(rex.requests.isEmpty)
    }

    func testMergedCapMustMatchEveryMemberInDestination() throws {
        let layout = try Fixture.layout()
        let pair = try XCTUnwrap(KeyPair(1, 2))
        let option = localOption(F.two.reference).choice

        var source = PadPreferences()
        XCTAssertTrue(source.setWide(pair, enabled: true))
        XCTAssertTrue(source.bind(F.one.reference, to: F.second, in: layout))
        let mergedDraft = try LayerDraft(exporting: Fixture.first, from: source)
        XCTAssertEqual(mergedDraft.entries.map(\.keys), [[1, 2]])

        var split = PadPreferences()
        XCTAssertTrue(split.bind(F.one.reference, to: F.otherLayer, in: layout))
        let unchanged = split
        XCTAssertFalse(mergedDraft.remap(key: 2, to: option, on: Fixture.second, in: layout, editing: &split))
        XCTAssertEqual(split, unchanged)

        let singleDraft = try LayerDraft(exporting: Fixture.second, from: split)
        XCTAssertFalse(singleDraft.remap(key: 1, to: option, on: Fixture.second, in: layout, editing: &source))
        XCTAssertNil(source.binding(for: F.otherLayer))
        XCTAssertTrue(mergedDraft.remap(key: 2, to: option, on: Fixture.second, in: layout, editing: &source))
        XCTAssertEqual(source.binding(for: F.otherLayer)?.keys, [1, 2])
        XCTAssertEqual(source.binding(for: F.otherLayer)?.target, F.two.reference)
        XCTAssertEqual(source.binding(for: F.first)?.target, F.one.reference)

        XCTAssertTrue(source.setWide(pair, enabled: false))
        XCTAssertThrowsError(try LayerDraft(exporting: Fixture.first, from: source))
    }

    func testRemapUsesExistingEligibilityAndConflictChecks() throws {
        let layout = try Fixture.layout()
        let pair = try XCTUnwrap(KeyPair(1, 2))
        var preferences = PadPreferences()
        XCTAssertTrue(preferences.bind(F.one.reference, to: F.first, in: layout))
        XCTAssertTrue(preferences.setWide(pair, enabled: true))
        XCTAssertTrue(preferences.bind(F.one.reference, to: F.otherLayer, in: layout))
        let draft = try LayerDraft(exporting: Fixture.second, from: preferences)
        let unchanged = preferences
        XCTAssertFalse(draft.remap(key: 1, to: localOption(F.two.reference).choice, on: Fixture.first,
                                   in: layout, editing: &preferences))
        var emptyDestination = PadPreferences()
        XCTAssertTrue(emptyDestination.setWide(pair, enabled: true))
        XCTAssertFalse(draft.remap(key: 2, to: localOption(F.two.reference).choice, on: Fixture.first,
                                   in: try Fixture.layout(shared: true), editing: &emptyDestination))
        XCTAssertTrue(emptyDestination.bindings.isEmpty)
        let malformed = ActionReference(action: RexTarget.actionID, parameters: [:])
        XCTAssertFalse(draft.remap(key: 2, to: localOption(malformed).choice, on: Fixture.second,
                                   in: layout, editing: &preferences))
        XCTAssertEqual(preferences, unchanged)
    }

    func testDecodeRejectsInvalidGroupsAndOverlappingKeys() {
        for group in ["[]", "[0]", "[14]", "[1,1]", "[2,1]", "[1,3]", "[1,2,3]"] {
            let data = Data(#"{"entries":[{"action":"rex.focus","gesture":"tap","keys":\#(group)}]}"#.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(LayerDraft.self, from: data), group)
        }
        for group in ["[1,2]", "[2]", "[2,5]"] {
            let data = Data("""
                {"entries":[{"action":"rex.focus","gesture":"tap","keys":[1,2]},
                            {"action":"recording.document","gesture":"tap","keys":\(group)}]}
                """.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(LayerDraft.self, from: data), group)
        }
    }

    func testUnknownActionSurvivesRoundTripWithoutExtraFieldsOrFallback() throws {
        let data = Data("""
            {"layer":2,"entries":[{"action":"future.action","gesture":"tap","keys":[1],
                                   "title":"Private display name","parameters":{"id":"Private destination"}}]}
            """.utf8)
        let draft = try JSONDecoder().decode(LayerDraft.self, from: data)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(draft)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self),
                       #"{"entries":[{"action":"future.action","gesture":"tap","keys":[1]}]}"#)
        XCTAssertEqual(try JSONDecoder().decode(LayerDraft.self, from: encoded), draft)
        var destination = PadPreferences()
        XCTAssertFalse(draft.remap(key: 1, to: localOption(F.two.reference).choice, on: Fixture.second,
                                   in: try Fixture.layout(), editing: &destination))
        XCTAssertTrue(destination.bindings.isEmpty)
    }
}

private func localOption(_ target: ActionReference) -> AvailableAction {
    AvailableAction(id: target, detail: "", state: "", help: "") {
        XCTFail("A portable draft ran a local action")
        return .completed
    }
}

private struct DocumentActions: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage)
    }
    let choice: ActionReference
    var id: ActionID { choice.action }
    let name = "Recording documents"
    let disclosure = ""
    let emptyMessage = ""

    nonisolated static func target(_ document: String) -> ActionReference {
        ActionReference(action: ActionID(rawValue: "recording.document")!, parameters: ["document": document])
    }

    func title(for target: ActionReference) -> String? {
        target == choice ? "Local document title" : nil
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] { [localOption(choice)] }
}
