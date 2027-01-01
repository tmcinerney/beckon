import BeckonActions
import Foundation
import XCTest
@testable import OrcaFocus

private let runtime = "00000000-0000-4000-8000-000000000001"
private let replacementRuntime = "00000000-0000-4000-8000-000000000002"
private let terminalSession = "00000000-0000-4000-8000-000000000003"
private let chatSession = "00000000-0000-4000-8000-000000000004"
private let leaf = "00000000-0000-4000-8000-000000000005"
private let chatLeaf = "00000000-0000-4000-8000-000000000006"
private let localFlags = ["--environment", "local", "--json"]

private let terminalRow = #"""
{"kind":"terminal","orcaSessionId":"\#(terminalSession)","paneKey":"tab-a:\#(leaf)",
 "worktreeId":"repo::sample","hostId":"local","agent":"codex","title":"  Implement feature  ",
 "repo":"Shared","workspace":"Fix labels","state":"working","lastAssistantMessage":"private fixture"}
"""#

private let chatRow = #"""
{"kind":"chat","orcaSessionId":"\#(chatSession)","paneKey":"structured-agent-session-\#(chatSession):\#(chatLeaf)",
 "worktreeId":"repo::sample","hostId":"local","agent":"claude","title":"Readme edits",
 "repo":"Shared","workspace":"Docs","state":"blocked"}
"""#

private let terminalInfo = #"""
{"tabId":"tab-a","leafId":"\#(leaf)","worktreeId":"repo::sample","executionHostId":"local",
 "handle":"term_valid","incarnationId":"live-one","connected":true,"verdict":"live"}
"""#

private let terminalSwitch = ["terminal", "switch", "--terminal", "term_valid"]
private let confirmedSwitch = #"{"focus":{"handle":"term_valid","tabId":"tab-a","worktreeId":"repo::sample","navigated":true}}"#

private actor MockOrca {
    private(set) var commands: [[String]] = []
    private var agents = "\(terminalRow),\(chatRow)"
    private var terminals = terminalInfo
    private var catalogRuntime = runtime
    private var switchReceipt = confirmedSwitch

    func setAgents(_ value: String) { agents = value }
    func setTerminals(_ value: String) { terminals = value }
    func setRuntime(_ value: String) { catalogRuntime = value }
    func setSwitchReceipt(_ value: String) { switchReceipt = value }

    func run(_ args: [String]) throws -> Data {
        XCTAssertEqual(Array(args.suffix(3)), localFlags)
        let command = Array(args.dropLast(3))
        commands.append(command)
        let reply: String
        switch command {
        case ["status"]:
            reply = #"{"target":{"kind":"local"},"app":{"running":true,"pid":123},"runtime":{"reachable":true,"runtimeId":"\#(catalogRuntime)"}}"#
        case ["agent", "list"]:
            reply = #"{"hostScope":{"hostIds":["local"]},"agents":[\#(agents)]}"#
        case ["terminal", "list", "--limit", "512"]:
            reply = #"{"hostScope":{"hostIds":["local"]},"terminals":[\#(terminals)]}"#
        case terminalSwitch: reply = switchReceipt
        default:
            XCTFail("Unexpected CLI operation: \(command)")
            throw OrcaProblem.invalidResponse
        }
        return Data(#"{"ok":true,"_meta":{"runtimeId":"\#(catalogRuntime)"},"result":\#(reply)}"#.utf8)
    }

    var mutations: [[String]] {
        commands.filter { $0.starts(with: ["terminal", "switch"]) || $0.starts(with: ["chat", "focus"]) }
    }
}

@MainActor
final class OrcaFocusTests: XCTestCase {
    private func actions(_ mock: MockOrca, running: @escaping () -> Bool = { true },
                         frontmost: @escaping () -> Bool = { true },
                         activate: @escaping () async throws -> Bool = { false },
                         poll: @escaping () async throws -> Void = {}) -> OrcaActions {
        OrcaActions(backend: OrcaBackend {
            RunningOrca(api: OrcaAPI { try await mock.run($0) }, pid: 123,
                        stillRunning: running, isFrontmost: frontmost,
                        requestActivation: activate, waitForActivation: poll)
        })
    }

    private func perform(_ action: AvailableAction) async throws -> AvailableAction.Outcome {
        guard case let .tap(operation) = action.operation else {
            XCTFail("Expected a tap action")
            throw OrcaProblem.invalidResponse
        }
        return try await operation()
    }

    func testDiscoveryNamesStatusAndNativeSupportOnCurrentCLI() async throws {
        let mock = MockOrca()
        let provider = actions(mock, frontmost: { false })
        let catalog = try await ActionLibrary([provider]).discover()
        XCTAssertEqual(catalog.groups.first?.options.map(\.displayTitle), ["Implement feature", "Readme edits"])
        let terminal = try XCTUnwrap(catalog.groups.first?.options.first)
        XCTAssertEqual(terminal.detail, "Shared · Fix labels · Terminal agent")
        XCTAssertEqual(terminal.state, "Working")
        let chat = try XCTUnwrap(catalog.groups.first?.options.last)
        XCTAssertEqual(chat.state, "Open in Orca")
        XCTAssertEqual(provider.title(for: chat.id), "Orca chat")
        XCTAssertEqual(chat.disabledReason, OrcaProblem.nativeChat.errorDescription)
        XCTAssertNil(catalog.operations[chat.id])
        XCTAssertEqual(catalog.operations.keys.map { $0 }, [terminal.id])
        let pending = await mock.mutations
        XCTAssertTrue(pending.isEmpty)

        let available = try XCTUnwrap(catalog.operations[terminal.id])
        let activity = try await ActionActivity.read([available])
        XCTAssertEqual(activity[terminal.id]?.phase, .running)
        guard case .selectedInBackground = try await perform(available) else {
            return XCTFail("Expected a confirmed selection with Orca in the background")
        }
        let submitted = await mock.mutations
        XCTAssertEqual(submitted, [terminalSwitch])
    }

    func testTerminalSelectionRejectsStaleAgentOrRuntime() async throws {
        for restart in [false, true] {
            let mock = MockOrca()
            let catalog = try await actions(mock).discover()
            let terminal = try XCTUnwrap(catalog.first)
            if restart {
                await mock.setRuntime(replacementRuntime)
            } else {
                await mock.setAgents(terminalRow.replacingOccurrences(of: terminalSession, with: replacementRuntime))
            }
            do {
                _ = try await perform(terminal)
                XCTFail("Expected the pinned target to become unavailable")
            } catch {
                XCTAssertEqual(error as? OrcaProblem, restart ? .restarted : .missing)
            }
            let submitted = await mock.mutations
            XCTAssertTrue(submitted.isEmpty)
        }
    }

    func testClosedOrSparseAgentRowsDoNotHideLiveChoices() async throws {
        let mock = MockOrca()
        let sparse = #"{"kind":"terminal","hostId":"local","state":"done","worktreeId":"repo::sample"}"#
        await mock.setAgents("\(terminalRow),\(sparse)")
        let discovered = try await actions(mock).discover()
        XCTAssertEqual(discovered.count, 1)
        XCTAssertNil(discovered.first?.choice.disabledReason)
    }

    func testOnlyOneLocalLiveTerminalCanBeSelected() async throws {
        let mock = MockOrca()
        let unknown = terminalRow.replacingOccurrences(of: terminalSession, with: replacementRuntime)
            .replacingOccurrences(of: #""local""#, with: #""paired-host""#)
        await mock.setAgents("\(terminalRow),\(unknown),\(chatRow)")
        for badInfo in [
            "\(terminalInfo),\(terminalInfo)",
            terminalInfo.replacingOccurrences(of: "term_valid", with: "--environment"),
            terminalInfo.replacingOccurrences(of: "repo::sample", with: "repo::other"),
            terminalInfo.replacingOccurrences(of: "live", with: "exited"),
        ] {
            await mock.setTerminals(badInfo)
            let catalog = try await ActionLibrary([actions(mock)]).discover()
            XCTAssertEqual(catalog.groups.first?.options.count, 2)
            XCTAssertTrue(catalog.operations.isEmpty)
        }
        let submitted = await mock.mutations
        XCTAssertTrue(submitted.isEmpty)
    }

    func testTerminalReceiptMustMatchAndConfirmNavigation() async throws {
        for bad in [
            confirmedSwitch.replacingOccurrences(of: "term_valid", with: "term_wrong"),
            confirmedSwitch.replacingOccurrences(of: "tab-a", with: "tab-b"),
            confirmedSwitch.replacingOccurrences(of: "repo::sample", with: "repo::other"),
            confirmedSwitch.replacingOccurrences(of: "true", with: "false"),
            #"{"focus":{"handle":"term_valid","navigated":true}}"#,
        ] {
            let mock = MockOrca()
            await mock.setSwitchReceipt(bad)
            let catalog = try await actions(mock, frontmost: { false }, activate: {
                XCTFail("An unconfirmed switch can’t request activation")
                return true
            }).discover()
            let terminal = try XCTUnwrap(catalog.first)
            do {
                _ = try await perform(terminal)
                XCTFail("An invalid receipt was accepted")
            } catch {
                XCTAssertEqual(error as? OrcaProblem, .unverified)
            }
            let submitted = await mock.mutations
            XCTAssertEqual(submitted.count, 1)
        }
    }

    func testTerminalActivationFollowsTheConfirmedSwitchAndChecksForeground() async throws {
        let mock = MockOrca()
        var foreground = false
        var requests = 0
        let catalog = try await actions(mock, frontmost: { foreground }, activate: {
            requests += 1
            let mutations = await mock.mutations
            XCTAssertEqual(mutations, [terminalSwitch])
            return true
        }, poll: { foreground = true }).discover()
        let terminal = try XCTUnwrap(catalog.first)
        XCTAssertEqual(requests, 0)
        guard case .focused = try await perform(terminal) else {
            return XCTFail("Expected confirmed foreground activation")
        }
        XCTAssertEqual(requests, 1)
        let mutations = await mock.mutations
        XCTAssertEqual(mutations, [terminalSwitch])
    }

    func testActivationWithoutForegroundConfirmationDoesNotReplaySwitch() async throws {
        for accepted in [false, true] {
            let mock = MockOrca()
            var requests = 0
            let catalog = try await actions(mock, frontmost: { false }, activate: {
                requests += 1
                return accepted
            }).discover()
            guard case .selectedInBackground = try await perform(XCTUnwrap(catalog.first)) else {
                return XCTFail("Expected confirmed navigation with Orca in the background")
            }
            XCTAssertEqual(requests, 1)
            let mutations = await mock.mutations
            XCTAssertEqual(mutations, [terminalSwitch])
        }
    }

    func testAlreadyForegroundSkipsActivationAndExitDuringActivationIsRejected() async throws {
        let mock = MockOrca()
        let foreground = try await actions(mock, activate: {
            XCTFail("Already frontmost")
            return true
        }).discover()
        guard case .focused = try await perform(XCTUnwrap(foreground.first)) else {
            return XCTFail("Expected foreground navigation")
        }

        var running = true
        let background = try await actions(mock, running: { running }, frontmost: { false }, activate: {
            running = false
            return true
        }).discover()
        do {
            _ = try await perform(XCTUnwrap(background.first))
            XCTFail("An exited process can’t retain a selection")
        } catch { XCTAssertEqual(error as? OrcaProblem, .restarted) }
    }

    func testNativeChatIsVisibleWithoutAnExecutableOperation() async throws {
        let mock = MockOrca()
        await mock.setAgents(chatRow)
        let provider = actions(mock)
        let catalog = try await provider.discover()
        let chat = try XCTUnwrap(catalog.first)
        XCTAssertEqual(chat.choice.disabledReason, OrcaProblem.nativeChat.errorDescription)
        XCTAssertNil(chat.activitySource)
        XCTAssertEqual(OrcaTarget(chat.id)?.session, chatSession)
        let discoveryCommands = await mock.commands
        do {
            _ = try await perform(chat)
            XCTFail("Dispatched a native chat with no exact focus command")
        } catch {
            XCTAssertEqual(error as? OrcaProblem, .nativeChat)
        }
        let commands = await mock.commands
        XCTAssertEqual(commands, discoveryCommands)
    }

    func testReplacedTerminalIncarnationCannotReportActivityOrReceiveSelection() async throws {
        let mock = MockOrca()
        let catalog = try await actions(mock).discover()
        let terminal = try XCTUnwrap(catalog.first)
        let current = try await ActionActivity.read([terminal])
        XCTAssertEqual(current[terminal.id], ActionActivity(phase: .running, focused: false))

        await mock.setTerminals(terminalInfo.replacingOccurrences(of: "live-one", with: "live-two"))
        let replaced = try await ActionActivity.read([terminal])
        XCTAssertTrue(replaced.isEmpty)
        do {
            _ = try await perform(terminal)
            XCTFail("Dispatched to a replaced Orca terminal")
        } catch {
            XCTAssertEqual(error as? OrcaProblem, .missing)
        }
        let submitted = await mock.mutations
        XCTAssertTrue(submitted.isEmpty)
    }

    func testProcessBoundsAndLiteralArguments() async throws {
        let echo = OrcaProcess(executable: URL(filePath: "/bin/echo"))
        let literal = try await echo.run(arguments: ["$(nothing)"])
        XCTAssertEqual(String(decoding: literal, as: UTF8.self), "$(nothing)\n")

        let noisy = OrcaProcess(executable: URL(filePath: "/usr/bin/yes"), outputLimit: 1024)
        do {
            _ = try await noisy.run(arguments: [])
            XCTFail("Exceeded limit")
        } catch {
            XCTAssertEqual(error as? OrcaProblem, .invalidResponse)
        }

        let slow = OrcaProcess(executable: URL(filePath: "/bin/sleep"), timeout: .milliseconds(75))
        do {
            _ = try await slow.run(arguments: ["3"])
            XCTFail("Exceeded timeout")
        } catch {
            XCTAssertEqual(error as? OrcaProblem, .timeout)
        }
        let cancelled = Task { try await slow.run(arguments: ["3"]) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Executed after cancellation")
        } catch is CancellationError {}
    }

    func testOrcaProcessUsesOnlyItsLocalLauncherEnvironment() async throws {
        let program = OrcaProcess(executable: URL(filePath: "/usr/bin/env"))
        let raw = try await program.run(arguments: [])
        let child = Set(String(decoding: raw, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            $0.split(separator: "=", maxSplits: 1).first.map(String.init)
        })
        XCTAssertEqual(child, ["HOME", "PATH", "TMPDIR"])
    }

    func testOptionalLiveReadOnlyDiscovery() async throws {
        guard ProcessInfo.processInfo.environment["BECKON_TEST_ORCA_DISCOVERY"] == "1" else {
            throw XCTSkip("Opt in on a Mac with an open Orca agent.")
        }
        let discovered = try await OrcaActions().discover()
        XCTAssertFalse(discovered.isEmpty)
        XCTAssertTrue(discovered.allSatisfy { OrcaTarget($0.id) != nil })
    }
}
