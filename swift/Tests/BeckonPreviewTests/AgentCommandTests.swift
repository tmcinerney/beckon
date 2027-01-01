import AppKit
import BeckonActions
import BeckonCommands
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
private final class OtherAgentSource: ActionProvider {
    let descriptor = ActionDescriptor(id: ActionID(rawValue: "other.agents")!,
                                      name: "Other", disclosure: "", emptyMessage: "", role: .agent)
    var calls = 0
    func title(for target: ActionReference) -> String? { nil }
    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        calls += 1
        return []
    }
}

/// Real command transport, preferences, receipt, discovery, and binding
/// service. Only the terminal app and the physical pad are replaced.
@MainActor
final class AgentCommandTests: XCTestCase, OffscreenControls {
    private let domain = "test.beckon.command.\(UUID().uuidString)"
    private let endpoint = URL(fileURLWithPath: "/private/tmp/beckon-test-\(UUID().uuidString)")
    private let rex = PreviewRex()
    private let unrelated = OtherAgentSource()
    private var fixture: PreviewFixture!
    private var access: CommandAccess!
    private var monitor: PadMonitor { fixture.monitor }
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }
    private var identity: [String: String] { ["REX_BLOCK": rex.destinations[0].blockID] }
    private let first = ["--profile", "0", "--layer", "1", "--key", "1"]
    private let other = ["--profile", "0", "--layer", "2", "--key", "1"]

    override func setUp() async throws {
        try await super.setUp()
        fixture = try PreviewFixture(rex: rex, otherProviders: [unrelated], approvals: .init(defaults: defaults))
        fixture.feed.approvalIdentity = PadFingerprint(product: 0x8298, serial: "fixture-device")
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        access = CommandAccess(monitor: monitor, defaults: defaults, domain: domain, directory: endpoint)
        access.restore()
    }

    override func tearDown() async throws {
        access?.stop()
        fixture?.remove()
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: endpoint)
        try await super.tearDown()
    }

    private func send(_ args: [String], env: [String: String]? = nil) async throws -> CommandReply {
        let wire = try CommandRequest(arguments: args, terminalEnvironment: env ?? identity).encoded()
        let destination = endpoint
        let response = try await Task.detached { try LocalCommandClient.send(wire, directory: destination) }.value
        return try JSONDecoder().decode(CommandReply.self, from: response)
    }

    private func check(_ args: [String], _ expected: CommandReply.Outcome,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let reply = try await send(args)
        XCTAssertEqual(reply.outcome, expected, reply.message, file: file, line: line)
    }

    func testDeviceToggleControlsTheRunningServiceWithoutEditingTheLayout() async throws {
        let window = OffscreenWindow(PreviewWindow(monitor: monitor, commandAccess: access)
            .environment(\.accessibilityEnabled, true), size: .init(width: 1024, height: 878), style: .titled)
        defer { window.close() }
        try await window.pick("Device")
        XCTAssertFalse(text(in: window.host).contains("Copy CLI path"))
        try await toggle(true, in: window)
        let labels = text(in: window.host)
        XCTAssertTrue(labels.contains("Copy CLI path"))
        XCTAssertTrue(labels.contains("Show agent skill"))
        try await check(["status"], .status)
        try window.captureFixture("Command-access")
        try await toggle(false, in: window)
        XCTAssertThrowsError(try LocalCommandClient.send(Data([1]), directory: endpoint))
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testManageAgentToolsKeepsAccountAccessIndependentAndPreferencesUnchanged() async throws {
        let home = fixture.root.appendingPathComponent("test-home")
        let tools = AgentToolLinks(app: home.appendingPathComponent("Applications/Preview.app"), home: home)
        let files = FileManager.default
        try files.createDirectory(at: tools.command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: tools.skill, withIntermediateDirectories: true)
        try files.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data().write(to: tools.command)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools.command.path)
        try Data().write(to: tools.skill.appendingPathComponent("SKILL.md"))
        let installed = AgentToolLinks(app: home.appendingPathComponent("Applications/Preview.app"), home: home)
        let window = OffscreenWindow(CommandAccessSettings(access: access, tools: installed).padding(12)
            .frame(width: 316, height: 500, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.accessibilityEnabled, true), size: .init(width: 316, height: 500), style: .titled)
        defer { window.close() }
        try await window.settle()
        try await press("Agent tools", .button, in: window)
        try await press("Install links", .button, in: window)
        XCTAssertTrue(installed.status().complete)
        XCTAssertFalse(access.enabled)
        try await toggle(true, in: window)
        XCTAssertEqual(window.host.bounds.size, NSSize(width: 316, height: 500))
        let button = try control("Remove links", .button, window.host)
        let frame = try XCTUnwrap(button.accessibilityFrame?())
        XCTAssertTrue(window.window.convertToScreen(window.host.convert(window.host.bounds, to: nil)).contains(frame))
        try window.captureFixture("Agent-tools")
        try await press("Remove links", .button, in: window)
        XCTAssertTrue(installed.status().linked.isEmpty)
        XCTAssertTrue(access.enabled)
        try await check(["status"], .status)
        XCTAssertFalse(try fixture.store.load().exists)
    }

    func testAccessCanBeRevokedWithNoLayoutOrPad() async throws {
        let offline = try PreviewFixture()
        defer { offline.remove() }
        access = CommandAccess(monitor: offline.monitor, defaults: defaults, domain: domain, directory: endpoint)
        access.setEnabled(true)
        XCTAssertNil(offline.monitor.session.layout)
        let window = OffscreenWindow(PreviewWindow(monitor: offline.monitor, commandAccess: access)
            .environment(\.accessibilityEnabled, true), size: .init(width: 1024, height: 676), style: .titled)
        defer { window.close() }
        try await window.settle()
        try await toggle(false, in: window)
        access.restore()
        XCTAssertFalse(access.enabled)
        XCTAssertThrowsError(try LocalCommandClient.send(Data([1]), directory: endpoint))
    }

    private func toggle(_ enabled: Bool, in window: OffscreenWindow<some View>) async throws {
        let switches = window.controls(NSSwitch.self)
        XCTAssertEqual(switches.count, 1)
        let control = try XCTUnwrap(switches.first)
        control.state = enabled ? .on : .off
        XCTAssertTrue(control.sendAction(try XCTUnwrap(control.action), to: try XCTUnwrap(control.target)))
        try await window.settle()
        XCTAssertEqual(access.enabled, enabled, access.error ?? "")
    }

    func testAccessStartsOffPersistsLocallyAndStopsImmediately() async throws {
        XCTAssertFalse(access.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        XCTAssertThrowsError(try LocalCommandClient.send(Data([1]), directory: endpoint))
        access.setEnabled(true)
        XCTAssertTrue(access.enabled, access.error ?? "")
        try await check(["status"], .status)
        access.stop()
        XCTAssertFalse(access.enabled)
        access = CommandAccess(monitor: monitor, defaults: defaults, domain: domain, directory: endpoint)
        access.restore()
        XCTAssertTrue(access.enabled)
        access.setEnabled(false)
        access.restore()
        XCTAssertFalse(access.enabled)
        XCTAssertThrowsError(try LocalCommandClient.send(Data([1]), directory: endpoint))
        XCTAssertFalse(try fixture.store.load().exists)
        XCTAssertFalse(monitor.editing)
    }

    func testCommandRoundTripPersistsAndActivatesOnlyTheRequestedKey() async throws {
        access.setEnabled(true)
        let status = try await send(["status"])
        XCTAssertEqual(status.profile, 0)
        XCTAssertEqual(status.onPad, 1)
        XCTAssertEqual(status.layers?.map(\.name), ["Home", "Editing"])
        XCTAssertEqual(status.layers?.first?.keys.prefix(2).map(\.state), [.free, .unavailable])
        let catalog = try await send(["agents"])
        XCTAssertEqual(catalog.agents?.count, 3)
        XCTAssertFalse(String(decoding: catalog.encoded(), as: UTF8.self).contains(rex.destinations[0].blockID))
        let initial = try fixture.store.load()
        let original = monitor.preferences
        let args = ["bind"] + other + ["--here"]
        try await check(args + ["--dry-run"], .wouldBind)
        XCTAssertEqual(try fixture.store.load(), initial)
        XCTAssertEqual(original, monitor.preferences)
        XCTAssertFalse(monitor.recovery.remembered)
        let bound = try await send(args)
        XCTAssertEqual(bound.outcome, .bound, bound.message)
        XCTAssertEqual(bound.active, true)
        let id = try XCTUnwrap(bound.agentID)
        XCTAssertTrue(try XCTUnwrap(catalog.agents).contains { $0.id == id })
        let saved = try fixture.store.load()
        XCTAssertEqual(saved.preferences.bindings.count, 1)
        XCTAssertEqual(saved.preferences.bindings.first?.target, rex.destinations[0].reference)
        XCTAssertEqual(saved.preferences.bindings.first?.id.position, PreviewFixture.second)
        XCTAssertEqual(monitor.bindings.active.count, 1)
        XCTAssertEqual(monitor.session.active, PreviewFixture.first)
        XCTAssertFalse(monitor.editing)
        XCTAssertTrue(monitor.recovery.remembered)
        try await check(args, .alreadyBound)
        try await check(["bind", "--profile", "0", "--layer", "2", "--first-free", "--here"], .alreadyBound)
        XCTAssertEqual(try fixture.store.load(), saved)
        let next = try await send(["status"])
        XCTAssertEqual(next.layers?.last?.keys[0].agentID, id)
        XCTAssertEqual(next.layers?.last?.keys[0].active, true)
        let different = try XCTUnwrap(catalog.agents?.first(where: { $0.id != id })?.id)
        try await check(["bind"] + other + ["--agent", different], .error)
        try await check(["release"] + other + ["--agent", different], .error)
        XCTAssertEqual(try fixture.store.load(), saved)
        try await check(["bind", "--profile", "0", "--layer", "1", "--first-free", "--agent", different], .bound)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        try await check(["release"] + other + ["--here", "--dry-run"], .wouldRelease)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        try await check(["release"] + other + ["--agent", id], .released)
        XCTAssertEqual(monitor.bindings.active.count, 1)
        XCTAssertEqual(monitor.profileBindings.first?.id.position, PreviewFixture.first)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertTrue(rex.focused.isEmpty)
        XCTAssertEqual(monitor.session.completed, 0)
    }

    func testHereDoesNotContactUnrelatedAgentSources() async throws {
        access.setEnabled(true)
        try await check(["agents"], .agents)
        XCTAssertEqual(unrelated.calls, 1)
        let preview = try await send(["bind"] + first + ["--here", "--dry-run"])
        XCTAssertEqual(preview.outcome, .wouldBind)
        let owner = try XCTUnwrap(preview.agentID)
        let pin = ["--here", "--expect", owner]
        let otherPane = ["REX_BLOCK": rex.destinations[1].blockID]
        let mismatch = try await send(["bind"] + first + pin, env: otherPane)
        XCTAssertEqual(mismatch.outcome, .error)
        XCTAssertFalse(try fixture.store.load().exists)
        try await check(["bind"] + first + pin, .bound)
        try await check(["release"] + first + pin, .released)
        XCTAssertEqual(unrelated.calls, 1)
    }

    func testFirstFreeUsesQuickSetupSlotsAndRechecksTheAgentAfterPreview() async throws {
        let layout = try DailySetupFixture.makeLayout(firstMic: true)
        fixture.feed.approvalConnection = 2
        monitor.receive(.connected(2, .bluetooth, .success(layout)))
        monitor.receive(.activity(2, .layer(PreviewFixture.first), 0, .ready, false))
        access.setEnabled(true)
        let groups = try await monitor.discoverAgents()
        let setup = LayerSetup(layout: layout, position: PreviewFixture.first,
                               preferences: monitor.preferences, groups: groups,
                               source: .selected(rex.destinations[0].reference.action))
        let automatic = ["bind", "--profile", "0", "--layer", "1", "--first-free", "--here"]
        let preview = try await send(automatic + ["--dry-run"])
        XCTAssertEqual(preview.outcome, .wouldBind)
        XCTAssertEqual(preview.key, 2, "Automatic placement preserves the mic on Key 1")
        XCTAssertEqual(preview.key, setup.suggestions.first?.id.number)
        try await check(["bind", "--profile", "0", "--layer", "1", "--key", "3", "--here"], .bound)
        let again = try await send(automatic)
        XCTAssertEqual(again.outcome, .alreadyBound)
        XCTAssertEqual(again.key, 3)
        XCTAssertEqual(monitor.profileBindings.count, 1)
    }

    func testClosedAgentCanBeRemovedByExactSavedIDAfterReconnect() async throws {
        access.setEnabled(true)
        let result = try await send(["bind"] + first + ["--here"])
        let id = try XCTUnwrap(result.agentID)
        rex.unavailable = true
        fixture.connect(2)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.active.isEmpty)
        try await check(["release"] + first + ["--here"], .error)
        try await check(["release"] + first + ["--agent", id], .released)
        XCTAssertEqual(try fixture.store.load().preferences.bindings, [])
        XCTAssertTrue(rex.focused.isEmpty)
    }

    func testSeveralClosedAgentsCanBeReleasedWithoutApprovingANewBinding() async throws {
        access.setEnabled(true)
        let a = try await send(["bind"] + first + ["--here"])
        let b = try await send(["bind"] + other + ["--here"], env: ["REX_BLOCK": rex.destinations[1].blockID])
        let firstID = try XCTUnwrap(a.agentID)
        let secondID = try XCTUnwrap(b.agentID)
        rex.unavailable = true
        fixture.connect(2)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.active.isEmpty)
        try await check(["release"] + first + ["--agent", firstID, "--dry-run"], .wouldRelease)
        XCTAssertEqual(monitor.profileBindings.count, 2)
        try await check(["release"] + first + ["--agent", firstID], .released)
        XCTAssertEqual(monitor.profileBindings.map(\.target), [rex.destinations[1].reference])
        XCTAssertTrue(monitor.bindings.active.isEmpty)
        rex.unavailable = false
        try await check(["bind"] + first + ["--here"], .error)
        rex.unavailable = true
        try await check(["release"] + other + ["--agent", secondID], .released)
        XCTAssertTrue(try fixture.store.load().preferences.bindings.isEmpty)
        XCTAssertFalse(monitor.recovery.remembered)
        XCTAssertTrue(rex.focused.isEmpty)
    }

    func testProfileGateWrongIdentityIneligibleAndOfflineNeverWrite() async throws {
        access.setEnabled(true)
        try await check(["bind", "--layer", "1", "--key", "1", "--here"], .error)
        try await check(["bind", "--profile", "1", "--layer", "1", "--key", "1", "--here"], .error)
        try await check(["bind", "--profile", "0", "--layer", "1", "--key", "2", "--here"], .error)
        let wrong = try await send(["bind"] + first + ["--here"], env: ["REX_BLOCK": "block:unknown"])
        XCTAssertEqual(wrong.outcome, .error)
        let wrongApp = try await send(["bind"] + first + ["--here"],
                                      env: ["ORCA_TERMINAL_HANDLE": rex.destinations[0].blockID])
        XCTAssertEqual(wrongApp.outcome, .error, "A handle from another integration must never select Rex")
        fixture.feed.approvalIdentity = nil
        try await check(["bind"] + first + ["--here", "--dry-run"], .error)
        try await check(["bind"] + first + ["--here"], .error)
        monitor.stop()
        try await check(["bind"] + first + ["--here"], .error)
        try await check(["status"], .error)
        XCTAssertFalse(try fixture.store.load().exists)
    }

    func testEditorHeldKeyAndExplicitPauseAreRespected() async throws {
        access.setEnabled(true)
        monitor.openSettings()
        try await check(["bind"] + first + ["--here"], .error)
        XCTAssertTrue(monitor.editing)
        monitor.setEditing(false)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 10, .ready, true))
        try await check(["bind"] + first + ["--here"], .error)
        XCTAssertFalse(try fixture.store.load().exists)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 100, .ready, false))
        try await check(["bind"] + first + ["--here"], .bound)
        monitor.pauseBindings()
        let original = try fixture.store.load()
        try await check(["bind"] + other + ["--here"], .error)
        XCTAssertEqual(try fixture.store.load(), original)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.recovery.remembered)
    }
}
