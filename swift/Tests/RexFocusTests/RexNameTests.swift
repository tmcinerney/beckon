import BeckonActions
import XCTest
@testable import RexFocus

@MainActor
final class RexNameTests: XCTestCase {
    func testUnnamedPanesUseProgramNamesWithIdentityOnlyInReferences() async throws {
        let client = NamingClient(["antigravity", "omp", "claude-code"])
        let actions = try await RexActions(client).discover()
        let catalog = try await client.discover()
        XCTAssertEqual(actions.map(\.id), catalog.panes.map(\.target.reference))
        XCTAssertEqual(actions.map { RexActions(client).title(for: $0.id) }, ["Antigravity", "Oh My Pi", "Claude Code"])
        XCTAssertEqual(actions.compactMap(\.choice.displayTitle), [])
        XCTAssertEqual(actions.map(\.choice.detail), ["Development", "Development", "Development"])
        XCTAssertEqual(actions.map(\.choice.state), ["Done", "Done", "Done"])
        for (option, pane) in zip(actions, catalog.panes) {
            XCTAssertFalse(option.choice.help.contains(pane.target.blockID))
            XCTAssertFalse(option.choice.detail.contains("12345678"))
        }
    }

    func testAmbiguousNamesStillDistinguishPanesAndPreserveUsefulWindowNames() async throws {
        let actions = try await RexActions(NamingClient(["claude-code", "claude-code", "claude-code"],
                                                      windows: ["Editor", "Editor", "Build"])).discover()
        XCTAssertEqual(Set(actions.map(\.id)).count, 3)
        XCTAssertEqual(Set(actions.map(\.choice.detail)).count, 3)
        XCTAssertTrue(actions[0].choice.detail.contains("Editor"))
        XCTAssertEqual(actions[2].choice.detail, "Development · Build")
    }

    func testNamedPaneHasContextAndGeneratedLabelsNeverReplaceIt() throws {
        let first = try XCTUnwrap(NamingClient(["claude-code"]).panes.first?.target)
        func name(session: String, window: String, label: String?) -> RexPaneNames.Name {
            let pane = RexPane(target: first, session: session, window: window, state: "done",
                               focused: false, label: label)
            return RexPaneNames(panes: [pane])[pane]
        }
        let draft = name(session: "Docs", window: "Window a4a46fa3", label: "Draft\nreview")
        XCTAssertEqual(draft.title, "Draft review")
        XCTAssertEqual(draft.detail, "Docs")
        XCTAssertEqual(name(session: first.sessionID, window: first.windowID, label: "shell").detail, "Rex")
        XCTAssertEqual(name(session: "Docs", window: "Docs", label: "Claude Code").detail, "Docs")
        XCTAssertEqual(name(session: "Docs", window: "Window layout", label: nil).detail, "Docs · Window layout")
        XCTAssertNil(name(session: "Docs", window: "Write", label: "hidden\u{202e}").title)
    }

    func testTitlePrecedenceKeepsPathsCommandsFlagsAndIDsOutOfChoices() async throws {
        let targets = NamingClient(Array(repeating: "codex", count: 4)).panes.map(\.target)
        let names: [(String, String?, String?)] = [
            ("Manual label", "Status title", "Terminal title"),
            ("shell", "Package versions", "codex resume"),
            ("Window a4a46fa3", "codex resume secret", "Repository changes overview"),
            ("/tmp/project", "Run --token example", "Pane \(targets[3].blockID)")
        ]
        let panes = zip(targets, names).map { target, names in
            RexPane(target: target, session: "/Users/person/work", window: "Development", state: "done",
                    focused: false, label: names.0, programTitle: names.1, terminalTitle: names.2)
        }
        let client = NamingClient(panes: panes)
        let provider = RexActions(client)
        let catalog = try await ActionLibrary([provider]).discover()
        let choices = try XCTUnwrap(catalog.groups.first?.options)
        XCTAssertEqual(choices.map(\.displayTitle), ["Manual label", "Package versions", "Repository changes overview", nil])
        XCTAssertTrue(choices.allSatisfy { $0.detail == "Development" && $0.help == "Codex · Development" })
        XCTAssertEqual(choices.map(\.id), targets.map(\.reference))
        XCTAssertEqual(provider.title(for: targets[0].reference), "Codex")
    }
}

@MainActor
private struct NamingClient: RexControlling {
    let panes: [RexPane]

    init(panes: [RexPane]) { self.panes = panes }

    init(_ programs: [String], windows: [String] = []) {
        panes = programs.enumerated().map { i, program in
            let target = RexTarget(hostID: "11111111-aaaa-1111-1111-111111111111",
                                   sessionID: "session:22222222-2222-2222-bbbb-222222222222",
                                   windowID: "window:12345678-3333-3333-3333-333333333333",
                                   blockID: "block:44444444-4444-4444-4444-444444\(i)44444", program: program)
            return RexPane(target: target, session: "Development",
                           window: windows.isEmpty ? "Window 12345678" : windows[i], state: "done", focused: i == 0)
        }
    }
    func discover() async throws -> RexCatalog {
        RexCatalog(client: .init(id: "client:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", pid: 17), panes: panes)
    }
    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        XCTFail("The picker cannot focus a pane during discovery")
        return .inBackground
    }
}
