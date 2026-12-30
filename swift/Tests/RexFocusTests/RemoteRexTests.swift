import BeckonActions
import XCTest
@testable import RexFocus

@MainActor
final class RemoteRexTests: XCTestCase {
    func testOptionalReadOnlySavedComputer() async throws {
        guard let name = ProcessInfo.processInfo.environment["BECKON_TEST_REMOTE_REX"] else {
            throw XCTSkip("Opt in with one saved Rex computer name.")
        }
        let entries = await RemoteRexActions.savedComputers()
        let matches = entries.filter { $0.name == "Rex · " + name }
        XCTAssertEqual(matches.count, 1)
        let entry = try XCTUnwrap(matches.first)
        let registry = IntegrationRegistry(native: [], optional: entries)
        let library = registry.library(enabling: [entry.id])
        let catalog = try await library.discover()
        let group = try XCTUnwrap(catalog.groups.first)
        XCTAssertEqual(catalog.groups.count, 1)
        XCTAssertFalse(group.options.isEmpty, group.emptyMessage)
        let sample = try await ActionActivity.read(Array(catalog.operations.values.prefix(6)))
        XCTAssertFalse(sample.isEmpty)
        XCTAssertTrue(Set(sample.keys).isSubset(of: Set(catalog.operations.keys)))
        print("Verified \(sample.count) remote statuses without a switch.")
    }
}

private let host = "11111111-2222-3333-4444-555555555555"
private let viewerID = "client:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
private let pane = RexTarget(hostID: host, sessionID: "session:" + host, windowID: "window:" + host,
                             blockID: "block:" + host, program: "demo")
private let saved = #"{"id":"host:\#(host)","label":"Studio","endpoints":["ssh://studio","ssh://backup"]}"#
private let socket = "unix:///Library/Application%20Support/rex/server.sock"

private func directory(_ hosts: String = saved) -> Data {
    Data(#"""
    {"localHost":"12345678-1234-5678-1234-567890123456","clientID":"client:12345678-1234-5678-1234-567890123456",
    "viewer":{"label":"air","version":"1","platform":"macos"},"socket":"\#(socket)","hosts":[\#(hosts)]}
    """#.utf8)
}

@MainActor
private final class RexTransport {
    var hosts = saved
    var remoteViewer = viewerID
    var reads = [String]()
    var offline = false
    var failedConnection = false
    var running = true

    func reply(_ args: [String]) throws -> Data {
        let routed = args.first == "-S"
        let offset = routed ? 2 : 0
        XCTAssertEqual(args.dropFirst(offset).prefix(5), ["--autostart=false", "--timeout", routed ? "2s" : "3s", "do", "-e"])
        let script = args[offset + 5]
        if !routed {
            XCTAssertEqual(script, RexScript.computers)
            return directory(hosts)
        }
        XCTAssertEqual(args[1], "ssh://studio/Library/Application%20Support/rex/server.sock")
        let json = Data(args[offset + 7].utf8)
        struct Request: Decodable {
            let operation: String?
            let clientID: String?
            let remote: [String: String]
            let targets: [RexTarget]?
            let target: RexTarget?
        }
        let request = try JSONDecoder().decode(Request.self, from: json)
        XCTAssertEqual(request.remote["label"], "air")
        XCTAssertFalse(script.contains(viewerID))
        let operation = request.operation ?? "activity"
        reads.append(operation)
        if offline { throw RexProblem.timeout }
        if failedConnection { throw RexProblem.invalidResponse }
        let target = String(decoding: try JSONEncoder().encode(pane), as: UTF8.self)
        if operation == "discover" {
            XCTAssertNil(request.clientID)
            XCTAssertEqual(script, RexScript.remoteDiscovery)
            let row = #"{"target":\#(target),"session":"Interview","window":"Edit","state":"idle","focused":false}"#
            return Data(#"{"clientID":"\#(remoteViewer)","count":1,"panes":[\#(row)]}"#.utf8)
        }
        guard request.clientID == remoteViewer else { return Data(#"{"problem":"client"}"#.utf8) }
        if operation == "activity" {
            XCTAssertEqual(script, RexScript.remoteActivity)
            XCTAssertEqual(request.targets, [pane])
            let row = #"{"target":\#(target),"state":"blocked","focused":true}"#
            return Data(#"{"clientID":"\#(remoteViewer)","count":1,"rows":[\#(row)]}"#.utf8)
        }
        XCTAssertEqual(script, RexScript.remoteSelection)
        XCTAssertEqual(request.target, pane)
        return Data(#"{"clientID":"\#(remoteViewer)","focused":\#(target)}"#.utf8)
    }

    func provider() throws -> RemoteRexActions {
        let computer = try XCTUnwrap(JSONDecoder().decode(RexDirectory.self, from: directory()).computers.first)
        let local = RexAPI { [self] args in try await reply(args) }
        return RemoteRexActions(computer: computer) { [self] in
            RemoteRexConnection(local: local, pid: 42,
                                activation: RexActivation(stillRunning: { self.running }, isFrontmost: { true },
                                                          requestActivation: { XCTFail("Already frontmost") }))
        }
    }
}

extension RemoteRexTests {
    func testOnlyExplicitSSHUsesAgentAndShorterDeadlines() {
        let process = RexProcess(executable: URL(filePath: "/unused"))
        let inherited = ["SSH_AUTH_SOCK": "/tmp/agent.sock", "REX_SERVER": "other", "SSH_ASKPASS": "ignored"]
        for args in [[], ["-S", "ssh://studio"], ["-S", "unix:///tmp/local.sock"]] {
            let options = process.options(arguments: args, inherited: inherited)
            XCTAssertTrue(options.environment.isEmpty)
            XCTAssertEqual(options.limit, .seconds(5))
        }
        let route = ["-S", "ssh://studio/rex.sock", "--autostart=false", "do", "-e"]
        for script in [RexScript.remoteDiscovery, RexScript.remoteActivity, RexScript.remoteSelection] {
            let options = process.options(arguments: route + [script], inherited: inherited)
            XCTAssertEqual(options.environment, ["SSH_AUTH_SOCK": "/tmp/agent.sock"])
            XCTAssertEqual(options.limit, script == RexScript.remoteSelection ? .seconds(4) : .milliseconds(2500))
        }
    }

    func testConnectionFailureMentionsTheSSHAgentWithoutPresumingAuthDenial() async throws {
        let server = RexTransport()
        server.failedConnection = true
        let catalog = try await ActionLibrary([server.provider()]).discover()
        XCTAssertTrue(catalog.operations.isEmpty)
        XCTAssertTrue(catalog.groups.first?.emptyMessage.contains("SSH agent") == true)
        XCTAssertEqual(server.reads, ["discover"])
    }

    func testOnlyUniqueSavedRoutesWithAnExplicitSocketAreOffered() async throws {
        func computers(_ entries: String) throws -> [RexComputer] {
            try JSONDecoder().decode(RexDirectory.self, from: directory(entries)).computers
        }
        for invalid in [saved + "," + saved, saved + "," + saved.replacingOccurrences(of: "Studio", with: "Other"),
                        saved + "," + saved.replacingOccurrences(of: host, with: UUID().uuidString),
                        saved.replacingOccurrences(of: "ssh://studio", with: "Other"),
                        saved.replacingOccurrences(of: "ssh://studio", with: "ssh://foo:secret@bar"),
                        saved.replacingOccurrences(of: "host:", with: "wrong:")] {
            XCTAssertTrue(try computers(invalid).isEmpty)
        }
        let computer = try XCTUnwrap(computers(saved).first)
        let updated = try XCTUnwrap(computers(saved.replacingOccurrences(of: "ssh://studio", with: "ssh://editor/socket")).first)
        XCTAssertEqual(updated.endpoint, "ssh://editor/socket")
        XCTAssertEqual(updated.id, computer.id)
        XCTAssertNotEqual(updated.revision, computer.revision)
        let library = IntegrationRegistry(native: [], optional: [computer.integration]).library(enabling: [])
        let snapshot = try await library.discover()
        XCTAssertTrue(snapshot.groups.isEmpty)
        XCTAssertTrue(library.title(for: computer.reference(pane.reference, viewer: viewerID)).contains("Off"))
    }

    func testReviewedRemoteActionsKeepLocalIdentitySeparateAndBatchActivity() async throws {
        let server = RexTransport()
        let provider = try server.provider()
        let options = try await provider.discover()
        let action = try XCTUnwrap(options.first)
        XCTAssertNil(action.choice.terminal)
        XCTAssertTrue(action.choice.detail.contains("Studio · Interview · Edit · Viewer air"))
        XCTAssertTrue(action.choice.help.contains(viewerID))
        XCTAssertTrue(provider.disclosure.contains("everyone"))
        XCTAssertNil(RexTarget(action.id))
        XCTAssertNil(provider.title(for: pane.reference))
        XCTAssertEqual(action.id.parameters["hostID"], host)
        XCTAssertEqual(action.id.parameters["viewerID"], viewerID)
        XCTAssertEqual(try JSONDecoder().decode(ActionReference.self, from: JSONEncoder().encode(action.id)), action.id)
        let sample = try await ActionActivity.read([action, action])
        XCTAssertEqual(sample, [action.id: ActionActivity(phase: .waiting, focused: true)])
        guard case let .tap(press) = action.operation else { return XCTFail() }
        guard case .focused = try await press() else { return XCTFail() }
        XCTAssertEqual(server.reads, ["discover", "activity", "focus"])
    }

    func testFailureAndReconnectNeverRedirectOrReplayAnApprovedPress() async throws {
        let server = RexTransport()
        let library = ActionLibrary([try server.provider()])
        let snapshot = try await library.discover()
        let action = try XCTUnwrap(snapshot.operations.values.first)
        guard case let .tap(press) = action.operation else { return XCTFail() }
        server.offline = true
        let offline = try await library.discover(resolving: [action.id])
        XCTAssertTrue(offline.operations.isEmpty)
        XCTAssertTrue(offline.groups.first?.emptyMessage.contains("offline") == true)
        do { _ = try await press(); XCTFail() } catch RexProblem.timeout {}
        server.offline = false
        let restored = try await library.discover(resolving: [action.id])
        XCTAssertNotNil(restored.operations[action.id])
        XCTAssertEqual(server.reads, ["discover", "discover", "focus", "discover"])
        server.remoteViewer = "client:" + UUID().uuidString
        let new = try await library.discover(resolving: [action.id])
        XCTAssertNil(new.operations[action.id])
        XCTAssertEqual(new.operations.count, 1)
        do { _ = try await ActionActivity.read([action]); XCTFail() } catch RexProblem.clientChanged {}
        do { _ = try await press(); XCTFail() } catch RexProblem.clientChanged {}
        let before = server.reads
        server.hosts = saved.replacingOccurrences(of: "studio", with: "replacement")
        do { _ = try await press(); XCTFail() } catch RexProblem.clientChanged {}
        server.hosts = saved
        server.running = false
        do { _ = try await press(); XCTFail() } catch RexProblem.clientChanged {}
        XCTAssertEqual(server.reads, before)
    }
}
