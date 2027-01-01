import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class BindingProposalTests: XCTestCase {
    private typealias Problem = BindingProposal.Problem

    func testReviewThenConfirmOnlyAddsOneDraftBinding() async throws {
        let proposal = try makeRequest(layer: 2, slot: 1)
        let layout = try Fixture.layout()
        let groups = try await discover()
        var prefs = PadPreferences.initial
        XCTAssertTrue(prefs.bind(target("existing"), to: .init(position: Fixture.first, number: 1), in: layout))
        let original = prefs
        let review = try proposal.review(on: Fixture.second, layout: layout, preferences: prefs, groups: groups)
        XCTAssertEqual(review.profileName, "Example")
        XCTAssertEqual(review.layerName, "Second")
        XCTAssertEqual(review.source, "Sample integration")
        XCTAssertEqual(review.title, "Review settings")
        XCTAssertEqual(review.detail, "Sample workspace")
        XCTAssertEqual(review.key, PhysicalKey(position: Fixture.second, number: 1))
        XCTAssertFalse(review.alreadyAssigned)
        XCTAssertEqual(prefs, original)

        let confirmed = try review.applying(on: Fixture.second, layout: layout, to: prefs, groups: try await discover())
        XCTAssertEqual(confirmed.binding(for: review.key)?.target, target())
        XCTAssertEqual(confirmed.bindings.filter { $0.id != review.key }, prefs.bindings)
        XCTAssertEqual(prefs, original)
        XCTAssertFalse(confirmed.hasKeyLighting)
    }

    func testDuplicateUnknownAndMalformedFieldsAreRejectedAtEveryDepth() throws {
        let request = #"""
            {"version":1,"profile":0,"layer":1,"slot":1,
             "target":{"action":"fixture.agent","parameters":{"session":"sample:active","scope":"test:\"quoted\""}}}
            """#
        XCTAssertEqual(try BindingProposal(data: Data(request.utf8)).target.parameters["scope"], "test:\"quoted\"")
        for (pattern, replacement) in [
            (#""version":1"#, #""version":1,"version":1"#),
            (#""profile":0"#, #""profile":0,"url":"example://foo""#),
            (#""slot":1"#, #""slot":1,"gesture":"hold""#),
            (#""slot":1"#, #""slot":1,"command":"mock""#),
            (#""slot":1"#, #""slot":true"#),
            (#""action":"fixture.agent""#, #""action":"fixture.agent","action":"fixture.agent""#),
            (#""action":"fixture.agent""#, #""action":"fixture.agent","other":"ignored""#),
            (#""session":"sample:active""#, #""session":"sample:active","\u0073ession":"sample:active""#),
            (#""session":"sample:active""#, #""session":{"executable":"mock"}"#),
        ] {
            let modified = request.replacingOccurrences(of: pattern, with: replacement)
            XCTAssertNotEqual(request, modified)
            XCTAssertThrowsError(try BindingProposal(data: Data(modified.utf8))) {
                XCTAssertEqual($0 as? Problem, .invalidDocument)
            }
        }
        for wrong in ["[]", "\(request) {}", " " + String(repeating: " ", count: 8192) + request] {
            XCTAssertThrowsError(try BindingProposal(data: Data(wrong.utf8))) {
                XCTAssertEqual($0 as? Problem, .invalidDocument)
            }
        }
    }

    func testVersionAndDestinationsMustBeExplicitAndSupported() throws {
        XCTAssertThrowsError(try makeRequest(version: 2)) { XCTAssertEqual($0 as? Problem, .unsupportedVersion) }
        XCTAssertThrowsError(try makeRequest(profile: -1)) { XCTAssertEqual($0 as? Problem, .invalidDestination) }
        XCTAssertThrowsError(try makeRequest(layer: 7)) { XCTAssertEqual($0 as? Problem, .invalidDestination) }
        XCTAssertThrowsError(try makeRequest(slot: 0)) { XCTAssertEqual($0 as? Problem, .invalidDestination) }
        XCTAssertThrowsError(try makeRequest(slot: 7)) { XCTAssertEqual($0 as? Problem, .invalidDestination) }
        XCTAssertThrowsError(try makeRequest(target: .init(action: target().action, parameters: [:]))) {
            XCTAssertEqual($0 as? Problem, .invalidDestination)
        }
    }

    func testDiscoveryOnlyOffersAgentTargetsThatCanBeNamedInAProposal() async throws {
        let generic = ActionReference(action: target().action, parameters: [:])
        let named = target()
        let agents = try await discover(references: [generic, named])
        XCTAssertEqual(agents.flatMap(\.options).map(\.id), [named])
        XCTAssertEqual(agents.flatMap(\.availableAgents).map(\.id), [named])
        let ordinary = try await discover(references: [generic], role: .general)
        XCTAssertEqual(ordinary.flatMap(\.options).map(\.id), [generic])
    }

    func testTargetMustBeExactEnabledAndUnique() async throws {
        let proposal = try makeRequest(target: target("caf\u{e9}"))
        let layout = try Fixture.layout()
        let prefs = PadPreferences.initial
        let nearly = try await discover(references: [target("cafe\u{301}")])
        let exact = try await discover(references: [proposal.target])
        let ambiguous = try await discover(references: [proposal.target, proposal.target])
        let disabled = try await discover(references: [proposal.target], disabledReason: "Current CLI cannot switch")
        let otherRole = try await discover(references: [proposal.target], role: .general)
        for groups in [[], nearly, ambiguous, disabled, otherRole, exact + exact] {
            XCTAssertThrowsError(try proposal.review(on: Fixture.first, layout: layout, preferences: prefs, groups: groups)) {
                XCTAssertEqual($0 as? Problem, .unavailableAction)
            }
        }
        XCTAssertNoThrow(try proposal.review(on: Fixture.first, layout: layout, preferences: prefs, groups: exact))
    }

    func testDifferentPinAndIneligibleControlsAreRejected() async throws {
        let proposal = try makeRequest()
        let layout = try Fixture.layout()
        let groups = try await discover()
        var prefs = PadPreferences.initial
        XCTAssertTrue(prefs.bind(target("other"), to: proposal.key, in: layout))
        XCTAssertThrowsError(try proposal.review(on: Fixture.first, layout: layout, preferences: prefs, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .occupiedKey)
        }
        XCTAssertThrowsError(try proposal.review(on: Fixture.second, layout: layout, preferences: prefs, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .wrongLayer)
        }
        let shared = try Fixture.layout(shared: true)
        XCTAssertThrowsError(try proposal.review(on: Fixture.first, layout: shared, preferences: .initial, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .unavailableKey)
        }
        let macro = try makeRequest(slot: 3)
        XCTAssertThrowsError(try macro.review(on: Fixture.first, layout: layout, preferences: .initial, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .unavailableKey)
        }
        prefs = PadPreferences.initial
        prefs.wideCaps = [try XCTUnwrap(KeyPair(1, 2))]
        XCTAssertThrowsError(try proposal.review(on: Fixture.first, layout: layout, preferences: prefs, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .unavailableKey)
        }
    }

    func testExistingExactPinIsIdempotentAndKeepsItsGesture() async throws {
        let request = try makeRequest()
        let layout = try Fixture.layout()
        let groups = try await discover()
        var prefs = PadPreferences.initial
        XCTAssertTrue(prefs.bind(request.target, to: request.key, in: layout))
        let pin = try XCTUnwrap(prefs.binding(for: request.key))
        XCTAssertTrue(prefs.changeGesture(.doubleTap, for: pin, in: layout))
        let review = try request.review(on: Fixture.first, layout: layout, preferences: prefs, groups: groups)
        XCTAssertTrue(review.alreadyAssigned)
        XCTAssertEqual(try review.applying(on: Fixture.first, layout: layout, to: prefs, groups: groups), prefs)
        XCTAssertEqual(prefs.binding(for: request.key)?.gesture, .doubleTap)
    }

    func testConfirmationRequiresCurrentLayoutLayerPreferencesAndAgent() async throws {
        let proposal = try makeRequest()
        let layout = try Fixture.layout()
        let reloaded = try InputLayout(keymap: Data(
            String(decoding: Fixture.keymap(), as: UTF8.self).replacingOccurrences(of: "First", with: "Renamed").utf8
        ), actions: Fixture.actions)
        let groups = try await discover()
        let prefs = PadPreferences.initial
        let review = try proposal.review(on: Fixture.first, layout: layout, preferences: prefs, groups: groups)
        var changed = prefs
        XCTAssertTrue(changed.bind(target("different agent"), to: proposal.key, in: layout))

        XCTAssertThrowsError(try review.applying(on: Fixture.first, layout: layout, to: changed, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .staleReview)
        }
        XCTAssertThrowsError(try review.applying(on: Fixture.first, layout: reloaded, to: prefs, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .staleReview)
        }
        XCTAssertThrowsError(try review.applying(on: Fixture.second, layout: layout, to: prefs, groups: groups)) {
            XCTAssertEqual($0 as? Problem, .staleReview)
        }
        XCTAssertThrowsError(try review.applying(on: Fixture.first, layout: layout, to: prefs, groups: [])) {
            XCTAssertEqual($0 as? Problem, .unavailableAction)
        }
        let renamed = try await discover(title: "Different title")
        let automated = try review.applying(on: Fixture.first, layout: layout, to: prefs, groups: renamed, matching: .identity)
        XCTAssertEqual(automated.binding(for: proposal.key)?.target, proposal.target)
        let other = try await discover(references: [target("a different target")])
        XCTAssertThrowsError(try review.applying(on: Fixture.first, layout: layout, to: prefs, groups: other, matching: .identity))
        XCTAssertThrowsError(try review.applying(on: Fixture.first, layout: layout, to: prefs, groups: renamed)) {
            XCTAssertEqual($0 as? Problem, .staleReview)
        }
    }

    private func target(_ session: String = "sample:active") -> ActionReference {
        ActionReference(action: ActionID(rawValue: "fixture.agent")!, parameters: ["session": session])
    }

    private func makeRequest(version: Int = 1, profile: Int = 0, layer: Int = 1, slot: Int = 1,
                             target exact: ActionReference? = nil) throws -> BindingProposal {
        let payload = String(decoding: try JSONEncoder().encode(exact ?? target()), as: UTF8.self)
        let data = Data(#"{"version":\#(version),"profile":\#(profile),"layer":\#(layer),"slot":\#(slot),"target":\#(payload)}"#.utf8)
        return try BindingProposal(data: data)
    }

    private func discover(references: [ActionReference]? = nil, disabledReason: String? = nil,
                          role: ActionRole = .agent, title: String = "Review settings") async throws -> [ActionGroup] {
        try await ActionLibrary([
            ProposalTestProvider(id: target().action, references: references ?? [target()],
                                 role: role, displayTitle: title, disabledReason: disabledReason),
        ]).discover().groups
    }
}

@MainActor
private struct ProposalTestProvider: ActionProvider {
    let id: ActionID
    let references: [ActionReference]
    let role: ActionRole
    let displayTitle: String
    let disabledReason: String?

    var descriptor: ActionDescriptor {
        .init(id: id, name: "Sample integration", disclosure: "", emptyMessage: "", role: role)
    }

    func title(for target: ActionReference) -> String? { displayTitle }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        references.map {
            AvailableAction(id: $0, detail: "Sample workspace", state: "Idle", help: "",
                            disabledReason: disabledReason, displayTitle: displayTitle) {
                XCTFail("A proposal must never run the selected action")
                return .completed
            }
        }
    }
}
