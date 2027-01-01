import BeckonActions
import XCTest
@testable import CreatorMicroMonitor

private final class LightRecorder: PadFeed {
    var requests = [KeyLightingSelection]()
    var clears = [UInt64]()
    @MainActor
    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        await consent()
    }
    func select(_ request: LayerSelection) { XCTFail("Lighting changed the layer") }
    func setKeyLighting(_ request: KeyLightingSelection) { requests.append(request) }
    func clearKeyLighting(connection: UInt64) { clears.append(connection) }
}

@MainActor
private final class TestAgents: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, role: .agent)
    }
    let id = ActionID(rawValue: "sample.agent")!
    let name = "Local agents"
    let disclosure = ""
    let emptyMessage = ""
    var target: ActionReference { ActionReference(action: id, parameters: ["id": "reviewed"]) }
    var reads = [Set<ActionReference>]()
    var state: ActionActivity? = .init(phase: .waiting, focused: true)
    var delay: CheckedContinuation<Void, Never>?
    var block = false
    var performed = 0
    var activeReads = 0
    var peakReads = 0

    func title(for target: ActionReference) -> String? { target == self.target ? "Agent" : nil }
    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        let source = ActionActivitySource { [self] refs in
            reads.append(refs)
            let sample = state
            activeReads += 1
            peakReads = max(peakReads, activeReads)
            defer { activeReads -= 1 }
            if block { await withCheckedContinuation { delay = $0 } }
            return sample.map { [target: $0] } ?? [:]
        }
        return [AvailableAction(id: target, detail: "", state: "", help: "", activitySource: source) { [self] in
            performed += 1
            return .completed
        }]
    }
}

@MainActor
final class KeyFeedbackTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let output = LightRecorder()
    private let held = RecordingHold()
    private let agents = TestAgents()
    private let first = PhysicalKey(position: Fixture.first, number: 1)
    private let second = PhysicalKey(position: Fixture.first, number: 2)
    private var monitor: PadMonitor!

    override func tearDown() async throws {
        agents.delay?.resume()
        monitor?.stop()
        monitor = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func prepare(_ mode: KeyLightingMode, transport: Transport = .bluetooth,
                         merged: Bool = false, confirm: Bool = true,
                         customize: ((inout PadPreferences, InputLayout) throws -> Void)? = nil) async throws {
        let store = PadPreferenceStore(url: root.appending(path: "layout.json"))
        let layout = try Fixture.layout()
        monitor = PadMonitor(store: store, providers: [held, agents]) { [output] _ in output }
        var prefs = PadPreferences()
        if merged { prefs.wideCaps = [try XCTUnwrap(KeyPair(1, 2))] }
        XCTAssertTrue(prefs.bind(held.reference, to: first, in: layout, trigger: .hold))
        if !merged { XCTAssertTrue(prefs.bind(agents.target, to: second, in: layout)) }
        prefs.setKeyLighting(mode, for: transport, layout: layout)
        try customize?(&prefs, layout)
        _ = try store.save(prefs, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(7, transport, .success(layout)))
        monitor.receive(.activity(7, .layer(Fixture.first), 0, .ready, false))
        let review = try await monitor.prepareBindings()
        if confirm { XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview))) }
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
    }

    private func edge(_ number: Int, _ down: Bool, at time: Int, otherHeld: Bool = false) {
        monitor.receive(.activity(7, .edge(route: "SA_\(number)", down: down), time, .ready, down || otherHeld))
    }

    private func until(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Missing feedback after a simulated input", file: file, line: line)
    }

    func testBothAddressesOfOneCapLightDuringExactlyOneOwnedShortcut() async throws {
        try await prepare(.presses, merged: true)
        edge(2, true, at: 40)
        XCTAssertTrue(monitor.feedback.indicators.isEmpty, "Do not claim a hold before admission")
        await monitor.bindings.job?.value
        XCTAssertEqual(monitor.feedback.indicators, [first: .shortcut])
        edge(1, true, at: 48)
        edge(2, false, at: 1000, otherHeld: true)
        XCTAssertEqual(held.events, ["down"])
        XCTAssertEqual(output.requests.count, 1)
        let red = try XCTUnwrap(output.requests.first)
        XCTAssertEqual(red.connection, 7)
        XCTAssertEqual(red.keys, [1, 2])
        XCTAssertEqual(red.appearance, .solid(color: 0xff0000, brightness: 0.25))
        XCTAssertTrue(red.intent.current)
        edge(1, false, at: 1200)
        XCTAssertFalse(red.intent.current)
        XCTAssertEqual(held.events, ["down", "up"])
        XCTAssertEqual(output.requests.map(\.appearance), [red.appearance, .clear])
        XCTAssertEqual(output.requests.last?.keys, [1, 2])
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
        XCTAssertEqual(monitor.session.completed, 1)
    }

    func testCustomPulseOnWideCapIsScaledOnceAndReleasesAfterSecondSwitch() async throws {
        let light = BindingLight(color: 0x315ee3, effect: .pulse, brightness: 0.8, speed: 0.7)
        try await prepare(.presses, merged: true) { prefs, layout in
            let pin = try XCTUnwrap(prefs.binding(for: self.first))
            XCTAssertTrue(prefs.setLight(light, for: .press, on: pin, in: layout))
        }
        edge(2, true, at: 50)
        await monitor.bindings.job?.value
        edge(1, true, at: 80)
        edge(1, false, at: 650, otherHeld: true)
        var expected = light
        expected.brightness = 0.2
        XCTAssertEqual(output.requests.map(\.appearance), [.effect(expected)])
        edge(2, false, at: 700)
        XCTAssertEqual(output.requests.map(\.appearance), [.effect(expected), .clear])
        XCTAssertEqual(output.requests.map(\.keys), [[1, 2], [1, 2]])
        XCTAssertEqual(held.events, ["down", "up"])
    }

    func testPressOverridesCustomStatusAndRestoresItOnRelease() async throws {
        var waiting = BindingLight(color: 0xfd8d11, effect: .breathe, brightness: 0.7, speed: 0.25)
        var touch = BindingLight(color: 0x4010ee, effect: .solid, brightness: 0.5)
        try await prepare(.agents) { prefs, layout in
            let pin = try XCTUnwrap(prefs.binding(for: self.second))
            XCTAssertTrue(prefs.setLight(waiting, for: .waiting, on: pin, in: layout))
            let changed = try XCTUnwrap(prefs.binding(for: self.second))
            XCTAssertTrue(prefs.setLight(touch, for: .press, on: changed, in: layout))
        }
        await until { !self.output.requests.isEmpty }
        waiting.brightness *= 0.95 * 0.25
        touch.brightness *= 0.25
        edge(2, true, at: 5)
        edge(2, false, at: 225)
        await monitor.bindings.job?.value
        XCTAssertEqual(output.requests.map(\.appearance), [.effect(waiting), .effect(touch), .effect(waiting)])
    }

    func testDefaultLeavesPhysicalPadAloneEvenWhenWindowShowsShortcut() async throws {
        try await prepare(.off)
        edge(1, true, at: 5)
        await monitor.bindings.job?.value
        XCTAssertEqual(monitor.feedback.indicators[first], .shortcut)
        monitor.stop()
        XCTAssertEqual(held.events, ["down", "up"])
        XCTAssertTrue(output.requests.isEmpty)
        XCTAssertTrue(output.clears.isEmpty)
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
    }

    func testPendingReviewDoesNotLightHardware() async throws {
        try await prepare(.presses, confirm: false)
        edge(1, true, at: 5)
        await monitor.bindings.job?.value
        XCTAssertEqual(monitor.feedback.indicators[first], .shortcut)
        edge(1, false, at: 950)
        XCTAssertTrue(output.requests.isEmpty)
        XCTAssertTrue(agents.reads.isEmpty)
    }

    func testPauseWhileRedOnUSBStopsTheHoldAndClearsHardware() async throws {
        try await prepare(.presses, transport: .usb)
        edge(1, true, at: 10)
        await monitor.bindings.job?.value
        XCTAssertEqual(output.requests.first?.appearance, .solid(color: 0xff0000, brightness: 1))
        monitor.bindings.pause()
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
        XCTAssertEqual(held.events, ["down", "up"])
        XCTAssertEqual(output.requests.last?.appearance, .clear)
        edge(1, false, at: 15)
        XCTAssertEqual(output.requests.count, 2)
    }

    func testHiddenWindowSamplesOnlyIfEnabledAndRestoresStatusAfterTap() async throws {
        try await prepare(.agents)
        let state = try XCTUnwrap(agents.state)
        await until { monitor.feedback.indicators[self.second] == .agent(state) }
        XCTAssertEqual(agents.reads, [[agents.target]])
        XCTAssertEqual(output.requests.first?.keys, [2])
        XCTAssertEqual(output.requests.first?.appearance, .solid(color: 0xffa518, brightness: 0.95 * 0.25))
        let retry = try XCTUnwrap(output.requests.first?.statusRetry)
        XCTAssertTrue(retry.current)
        edge(2, true, at: 10)
        XCTAssertFalse(retry.current)
        XCTAssertNil(output.requests.last?.statusRetry, "A press cannot repeat an entry light")
        XCTAssertEqual(monitor.feedback.indicators[second], .press)
        edge(2, false, at: 120)
        await monitor.bindings.job?.value
        XCTAssertEqual(monitor.feedback.indicators[second], .agent(state))
        XCTAssertEqual(output.requests.count, 3)
        XCTAssertEqual(agents.performed, 1)
        monitor.receive(.activity(7, .layer(Fixture.second), 125, .ready, false, source: .sensor))
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
        XCTAssertEqual(output.clears, [7])
    }

    func testMissingAgentDoesNotStartAnActionOrLeaveStaleFeedback() async throws {
        agents.state = nil
        try await prepare(.presses)
        XCTAssertTrue(agents.reads.isEmpty)
        monitor.feedback.setVisible(true, on: monitor)
        await until { monitor.feedback.missingStatus.contains(self.second) }
        XCTAssertEqual(agents.performed, 0)
        XCTAssertTrue(output.requests.isEmpty)
        monitor.feedback.setVisible(false, on: monitor)
        XCTAssertTrue(monitor.feedback.missingStatus.isEmpty)
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
    }

    func testMultipleSelectionsDuringOneSlowReadOnlyPublishTheFreshStatus() async throws {
        agents.block = true
        try await prepare(.agents)
        await until { agents.delay != nil }
        for time in [100, 900] {
            edge(2, true, at: time)
            edge(2, false, at: time + 180)
            await monitor.bindings.job?.value
        }
        XCTAssertEqual(agents.performed, 2)
        XCTAssertEqual(agents.reads.count, 1)
        let fresh = ActionActivity(phase: .done, focused: false)
        agents.state = fresh
        agents.block = false
        agents.delay?.resume()
        agents.delay = nil
        await until { monitor.feedback.indicators[self.second] == .agent(fresh) }
        XCTAssertEqual(agents.peakReads, 1)
        XCTAssertEqual(agents.reads.count, 2)
        XCTAssertFalse(output.requests.contains { $0.appearance == .solid(color: 0xffa518, brightness: 0.95 * 0.25) })
        XCTAssertEqual(output.requests.last?.appearance, .solid(color: 0x20c873, brightness: 0.45 * 0.25))
    }

    func testHiddenPressOnlyModeStaysIdleAfterASelection() async throws {
        try await prepare(.presses)
        edge(2, true, at: 150)
        edge(2, false, at: 340)
        await monitor.bindings.job?.value
        XCTAssertEqual(agents.performed, 1)
        XCTAssertTrue(agents.reads.isEmpty)
        XCTAssertEqual(output.requests.map(\.appearance), [.solid(color: 0x19cbac, brightness: 0.25), .clear])
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
    }

    func testStaleResponseAfterDisconnectCannotRepaintADifferentPad() async throws {
        agents.block = true
        try await prepare(.agents)
        await until { agents.delay != nil }
        monitor.receive(.link(.waiting))
        monitor.receive(.connected(8, .usb, .success(try Fixture.layout())))
        agents.delay?.resume()
        agents.delay = nil
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(monitor.feedback.indicators.isEmpty)
        XCTAssertTrue(output.requests.isEmpty)
    }

    func testAllAgentStatesHaveDistinctLabelsAndColorRespectsTransport() {
        let values: [ActionActivity.Phase] = [.running, .waiting, .done, .failed, .idle, .unknown]
        let indicators = values.map { KeyIndicator.agent(.init(phase: $0, focused: false)) }
        XCTAssertEqual(Set(indicators.map(\.label)).count, values.count)
        XCTAssertEqual(Set(indicators.compactMap(\.color)).count, values.count - 1)
        XCTAssertNil(indicators.last?.physical(mode: .agents, transport: .usb))
        XCTAssertNil(indicators.first?.physical(mode: .presses, transport: .bluetooth))
        XCTAssertEqual(indicators.first?.physical(mode: .agents, transport: .usb),
                       .solid(color: 0x4285ff, brightness: 0.45))
    }

    func testFocusedCompletedAndIdleAgentsUsePurpleWithTheExistingPowerLimit() {
        for phase: ActionActivity.Phase in [.done, .idle] {
            let focused = KeyIndicator.agent(.init(phase: phase, focused: true))
            let background = KeyIndicator.agent(.init(phase: phase, focused: false))
            XCTAssertNotEqual(focused.color, background.color)
            XCTAssertEqual(focused.label, "\(phase.label) · Focused in session")
            XCTAssertEqual(focused.physical(mode: .agents, transport: .usb),
                           .solid(color: KeyIndicator.focusColor, brightness: 0.95))
            XCTAssertEqual(focused.physical(mode: .agents, transport: .bluetooth),
                           .solid(color: KeyIndicator.focusColor, brightness: 0.95 * 0.25))
            XCTAssertNil(focused.physical(mode: .presses, transport: .bluetooth))
        }
        let unavailable = KeyIndicator.agent(.init(phase: .unknown, focused: true))
        XCTAssertNil(unavailable.physical(mode: .agents, transport: .usb))
    }
}
