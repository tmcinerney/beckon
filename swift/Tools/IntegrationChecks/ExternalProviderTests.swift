import AppKit
import BeckonActions
import BeckonCommands
import BundledIntegrations
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

private struct DraftEditor: View {
    let session: MonitorSession
    let picker: BindingPicker
    let key: PhysicalKey
    let changed: (PadPreferences) -> Void
    @State private var preferences = PadPreferences.initial

    var body: some View {
        BindingSettings(layout: session.layout, bindings: picker,
            preferences: Binding(get: { preferences }, set: { preferences = $0; changed($0) }),
            position: key.position, number: key.number, editable: true)
    }
}

/// Only compiled in the independent sample build, never included in the app.
@MainActor
final class ExternalProviderTests: XCTestCase, OffscreenControls {
    func testStudioUsesTheSameAgentCommandsWithoutBundledProviders() async throws {
        let domain = "test.beckon.studio.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let providers = BundledIntegrations.available
        let studio = try XCTUnwrap(providers.first)
        let host = PadMonitor(store: fixture.store, integrations: providers,
                              approvals: .init(defaults: defaults)) { _ in fixture.feed }
        defer { host.stop() }
        let commands = AgentCommands(monitor: host)
        func send(_ args: [String]) async throws -> CommandReply {
            try await commands.handle(CommandRequest(arguments: args, terminalEnvironment: [:]))
        }
        let off = try await send(["agents"])
        XCTAssertEqual(off.agents?.count, 0)
        await host.loadPreferences()
        host.start()
        fixture.feed.approvalConnection = 1
        fixture.feed.approvalIdentity = PadFingerprint(product: 0x8298, serial: "studio")
        host.receive(.connected(1, .bluetooth, .success(fixture.layout)))
        host.receive(.activity(1, .layer(PreviewFixture.first), 0, .ready, false))
        var selection = host.integrationSettings
        selection.set(studio, enabled: true)
        host.setEditing(true)
        try host.saveIntegrations(selection, replacing: host.integrationSettings)
        host.setEditing(false)
        let on = try await send(["agents"])
        XCTAssertEqual(on.agents?.map(\.title), ["Layout review", "Icon export"])
        let id = try XCTUnwrap(on.agents?.first?.id)
        let args = ["--profile", "0", "--layer", "1", "--key", "1", "--agent", id]
        let result = try await send(["bind"] + args)
        XCTAssertEqual(result.outcome, .bound, result.message)
        XCTAssertEqual(result.active, true)
        let status = try await send(["status"])
        XCTAssertEqual(status.layers?.first?.keys.first?.title, "Layout review")
        let released = try await send(["release"] + args)
        XCTAssertEqual(released.outcome, .released)
        XCTAssertTrue(host.profileBindings.isEmpty)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testThirdPartyAgentUsesTheUsualPickerGestureLightAndActivity() async throws {
        let optional = BundledIntegrations.available
        XCTAssertEqual(optional.map(\.name), ["Studio"])
        let entry = try XCTUnwrap(optional.first)
        let registry = IntegrationRegistry(native: BundledIntegrations.native, optional: optional)
        XCTAssertTrue(registry.conflicts.isEmpty)
        let off = registry.library(enabling: [])
        let disabled = try await off.discover(only: entry.actions)
        XCTAssertTrue(disabled.groups.isEmpty)
        let active = registry.library(enabling: [entry.id])
        let catalog = try await active.discover(only: entry.actions)
        let group = try XCTUnwrap(catalog.groups.first)
        XCTAssertEqual(group.descriptor.role, .agent)
        let choice = try XCTUnwrap(group.options.first)
        XCTAssertEqual(off.title(for: choice.id), "Studio · Off")
        XCTAssertEqual(active.title(for: choice.id), "Layout review")
        XCTAssertEqual(catalog.operations.count, 2)

        let target = PhysicalKey(position: PreviewFixture.first, number: 1)
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        var enabled = IntegrationSettings()
        enabled.set(entry, enabled: true)
        let host = PadMonitor(store: fixture.store, integrations: optional) { _ in fixture.feed }
        let picker = host.picker(for: enabled)
        var preferences = PadPreferences.initial
        fixture.connect(1)
        let editor = DraftEditor(session: fixture.monitor.session, picker: picker, key: target) { preferences = $0 }
        let window = OffscreenWindow(editor.padding(20).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.accessibilityEnabled, true), size: .init(width: 670, height: 385))
        defer { window.close() }
        try await window.settle()
        try await press("Assign Layout review", .button, in: window)
        let pin = try XCTUnwrap(preferences.binding(for: target))
        XCTAssertEqual(pin.target, choice.id)
        XCTAssertEqual(pin.gesture, .tap)
        try await window.pick("Key light")
        XCTAssertEqual(window.controls(NSColorWell.self).count, 1)
        try await window.pick("Action")
        try window.captureFixture("External-provider")
        let purple = BindingLight(color: 0x9933ff, effect: .pulse, brightness: 0.7)
        XCTAssertTrue(preferences.setLight(purple, for: .working, on: pin, in: fixture.layout))
        let saved = try PadPreferenceDocument.decode(JSONEncoder().encode(PadPreferenceDocument(preferences)))
        let restored = try XCTUnwrap(saved.binding(for: target))
        XCTAssertEqual(restored.light(for: .working), purple)
        let selected = try XCTUnwrap(catalog.operations[restored.target])
        let before = try await ActionActivity.read([selected])
        XCTAssertEqual(before[restored.target], .init(phase: .running, focused: false))
        guard case .tap(let run) = selected.operation else { return XCTFail("Missing tap") }
        _ = try await run()
        let after = try await ActionActivity.read([selected])
        XCTAssertEqual(after[restored.target], .init(phase: .running, focused: true))
        let indicator = KeyIndicator.agent(try XCTUnwrap(after[restored.target]))
        XCTAssertEqual(indicator.light(for: restored)?.effect, .pulse)
        XCTAssertEqual(indicator.light(for: restored)?.color, purple.color)
        XCTAssertTrue(fixture.feed.lights.isEmpty)
    }
}
