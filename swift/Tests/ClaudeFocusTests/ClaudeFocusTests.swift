import AppKit
import BeckonActions
import XCTest
@testable import ClaudeFocus

@MainActor
final class ClaudeFocusTests: XCTestCase {
    private let id = "c0000000-0000-4000-8000-000000000001"
    private let app = ClaudeProcess(pid: 41, started: Date(timeIntervalSince1970: 123),
                                    bundleURL: URL(filePath: "/Test/Claude.app"))

    func testManualInputAcceptsOnlyExistingChatURLsAndUUIDs() throws {
        let actions = ClaudeActions(workspace: .init(running: { nil }, open: { _, _ in
            XCTFail("Manual input can’t open a URL")
            return nil
        }))
        let add = try XCTUnwrap(actions.descriptor.manualEntry).makeChoice
        let choice = try XCTUnwrap(add(" Release review ", "https://claude.ai/chat/" + id))
        XCTAssertEqual(choice.displayTitle, "Release review")
        XCTAssertEqual(choice.id.parameters, ["id": id, "label": "Release review"])
        XCTAssertEqual(actions.title(for: choice.id), "Release review")
        for input in ["claude://claude.ai/chat/" + id, id.uppercased(), " \(id)\n"] {
            XCTAssertEqual(add("Release review", input)?.id, choice.id)
        }
        for input in [
            "https://claude.ai/share/\(id)",
            "https://claude.ai/chat/\(id)?q=Hello", "https://claude.ai/chat/\(id)?",
            "claude://claude.ai/chat/\(id)#", "claude://claude.ai/chat/\(id)/",
            "https://claude.ai:443/chat/\(id)", "https://claude.ai@host.invalid/chat/\(id)",
            "https://host.invalid/chat/\(id)", "http://claude.ai/chat/\(id)",
            "https://claude.ai/chat/%63\(id.dropFirst())", "claude://claude.ai/chat/\(id)\u{200b}",
            "claude://claude.ai/project/\(id)", "claude://claude.ai/new", "claude://code/new",
            "claude://cowork/new", "claude://claude.ai/chat/invalid"
        ] {
            XCTAssertNil(add("Release review", input), input)
        }
        for label in ["", " ", "Line\nbreak", "Hidden\u{202e}", "Hidden\u{200b}", "Path/file",
                      String(repeating: "x", count: 33)] {
            XCTAssertNil(add(label, id))
        }
        for parameters in [
            ["id": id, "label": "Label", "prompt": "Text"], ["id": id.uppercased(), "label": "Label"],
            ["id": id, "label": " Label"], ["id": "https://claude.ai/chat/" + id, "label": "Label"]
        ] {
            XCTAssertNil(actions.title(for: ActionReference(action: choice.id.action, parameters: parameters)))
        }
    }

    func testDiscoveryDoesNotOpenAndSubmissionTargetsTheReviewedBundle() async throws {
        var processChecks = 0
        var pending = [(URL, URL)]()
        let actions = ClaudeActions(workspace: .init(running: {
            processChecks += 1
            return self.app
        }, open: { url, bundle in
            pending.append((url, bundle))
            return self.app
        }))
        let target = try target(for: actions)
        let empty = try await actions.discover()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(processChecks, 0)
        let resolved = try await actions.discover(for: [target])
        XCTAssertTrue(pending.isEmpty)
        let operation = try XCTUnwrap(resolved.first)
        XCTAssertEqual(operation.choice.displayTitle, "Release review")
        XCTAssertNil(operation.activitySource)
        guard case let .tap(tap) = operation.operation else { return XCTFail("Expected a tap") }
        if case .submitted = try await tap() {} else { XCTFail("App receipt is only a submission") }
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.0.absoluteString, "claude://claude.ai/chat/\(id)")
        XCTAssertEqual(pending.first?.1, app.bundleURL)

        let options = ClaudeWorkspace.configuration()
        XCTAssertTrue(options.activates)
        XCTAssertFalse(options.createsNewApplicationInstance)
        XCTAssertFalse(options.allowsRunningApplicationSubstitution)
        XCTAssertFalse(options.promptsUserIfNeeded)
        XCTAssertFalse(options.addsToRecentItems)
    }

    func testQuittingBetweenReviewAndTapRejectsAndDoesNotReopen() async throws {
        var running: ClaudeProcess? = app
        let actions = ClaudeActions(workspace: .init(running: { running }, open: { _, _ in
            XCTFail("Closed or replaced app can’t receive a URL")
            return nil
        }))
        let target = try target(for: actions)
        let choices = try await actions.discover(for: [target])
        let operation = try XCTUnwrap(choices.first)
        guard case let .tap(tap) = operation.operation else { return XCTFail("Expected a tap") }
        for state in [nil, restarted] {
            running = state
            do {
                _ = try await tap()
                XCTFail("Accepted a different running process")
            } catch { XCTAssertEqual(error as? ClaudeProblem, .changed) }
        }
    }

    func testSavedConversationStaysVisibleWhileClaudeIsClosed() async throws {
        let actions = ClaudeActions(workspace: .init(running: { nil }, open: { _, _ in
            XCTFail("Discovery can’t open Claude")
            return nil
        }))
        let target = try target(for: actions)
        let catalog = try await ActionLibrary([actions]).discover(resolving: [target])
        let choice = try XCTUnwrap(catalog.groups.first?.options.first)
        XCTAssertEqual(choice.id, target)
        XCTAssertEqual(choice.displayTitle, "Release review")
        XCTAssertEqual(choice.state, "Unavailable")
        XCTAssertEqual(choice.disabledReason, ClaudeProblem.unavailable.errorDescription)
        XCTAssertNil(catalog.operations[target])
    }

    func testUnconfirmedHandoffDoesNotReportSubmissionOrRetry() async throws {
        for returned in [restarted, nil] {
            var submissions = 0
            let actions = ClaudeActions(workspace: .init(running: { self.app }, open: { _, _ in
                submissions += 1
                return returned
            }))
            let choices = try await actions.discover(for: [target(for: actions)])
            let operation = try XCTUnwrap(choices.first)
            guard case let .tap(tap) = operation.operation else { return XCTFail("Expected a tap") }
            do {
                _ = try await tap()
                XCTFail("Reported an unconfirmed submission")
            } catch { XCTAssertEqual(error as? ClaudeProblem, .unconfirmed) }
            XCTAssertEqual(submissions, 1)
        }
    }

    func testCancellationDuringLinkHandoffIsPropagatedWithoutRetry() async throws {
        var submissions = 0
        let actions = ClaudeActions(workspace: .init(running: { self.app }, open: { _, _ in
            submissions += 1
            withUnsafeCurrentTask { $0?.cancel() }
            return self.app
        }))
        let choices = try await actions.discover(for: [target(for: actions)])
        let operation = try XCTUnwrap(choices.first)
        guard case let .tap(tap) = operation.operation else { return XCTFail("Expected a tap") }
        let dispatch = Task { try await tap() }
        do {
            _ = try await dispatch.value
            XCTFail("A cancelled operation can't report submission")
        } catch is CancellationError {}
        XCTAssertEqual(submissions, 1)
    }

    private var restarted: ClaudeProcess {
        ClaudeProcess(pid: app.pid, started: app.started.addingTimeInterval(1), bundleURL: app.bundleURL)
    }

    private func target(for actions: ClaudeActions) throws -> ActionReference {
        try XCTUnwrap(actions.descriptor.manualEntry?.makeChoice("Release review", id)).id
    }
}
