import BeckonActions
import XCTest
import RexFocus
@testable import CreatorMicroMonitor

@MainActor
final class RecordingRexClient: RexControlling {
    var available = [PinnedFixture.one, PinnedFixture.two]
    var paneLabels: [RexTarget: String] = [:]
    let client = RexClient(id: "client:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", pid: 123)
    var requests: [RexTarget] = []
    var failure: RexProblem?
    var selection = RexSelection.frontmost
    var duringDiscovery: (() -> Void)?
    var duringFocus: (() async -> Void)?

    func discover() async throws -> RexCatalog {
        duringDiscovery?()
        return RexCatalog(client: client, panes: available.map {
            RexPane(target: $0, session: "Test", window: "Agents", state: "done", focused: false,
                    label: paneLabels[$0])
        })
    }

    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        XCTAssertEqual(self.client, client)
        requests.append(target)
        await duringFocus?()
        if let failure { throw failure }
        return selection
    }
}

final class NoLayerWritesFeed: PadFeed {
    @MainActor
    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        await consent()
    }

    func select(_ request: LayerSelection) { XCTFail("A binding tried to switch the hardware layer") }
}

@MainActor
final class BindingServiceTests: XCTestCase {
    typealias F = PinnedFixture

    private func run(merged: Bool = false, _ check: (PadMonitor, RecordingRexClient) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appending(path: "beckon/pad-layout.json"))
        let rex = RecordingRexClient()
        let monitor = PadMonitor(store: store, providers: [RexActions(rex)]) { _ in NoLayerWritesFeed() }
        defer { monitor.stop() }
        let layout = try Fixture.layout()
        var value = PadPreferences()
        if merged { value.wideCaps = [try XCTUnwrap(KeyPair(1, 2))] }
        XCTAssertTrue(value.bind(F.one.reference, to: F.first, in: layout))
        if !merged { XCTAssertTrue(value.bind(F.two.reference, to: F.second, in: layout)) }
        _ = try store.save(value, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        try await check(monitor, rex)
    }

    private func enable(_ monitor: PadMonitor) async throws {
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
    }

    private func tap(_ monitor: PadMonitor, _ number: Int = 1, at: Int = 10, duration: Int = 100) async {
        monitor.receive(.activity(1, .edge(route: "SA_\(number)", down: true), at, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_\(number)", down: false), at + duration, .ready, false))
        await monitor.bindings.job?.value
    }

    func testOptInSwitchBackAndUnboundLayer() async throws {
        try await run { monitor, rex in
            await tap(monitor)
            XCTAssertTrue(rex.requests.isEmpty)
            try await enable(monitor)
            await tap(monitor, at: 200, duration: 390)
            XCTAssertEqual(monitor.bindings.result, .focused(F.one.title))
            await tap(monitor, 2, at: 600)
            XCTAssertEqual(monitor.bindings.result, .focused(F.two.title))
            XCTAssertEqual(monitor.outcomes.counts.foreground, 2)
            XCTAssertEqual(monitor.outcomes.counts.background, 0)
            monitor.receive(.activity(1, .layer(Fixture.second), 750, .ready, false))
            await tap(monitor, 2, at: 800)
            XCTAssertTrue(monitor.bindings.enabled)
            monitor.receive(.activity(1, .layer(Fixture.first), 920, .ready, false))
            await tap(monitor, at: 1000, duration: 500)
            XCTAssertEqual(monitor.bindings.result, .held)
            XCTAssertEqual(rex.requests, [F.one, F.two])
            monitor.bindings.pause()
            await tap(monitor, at: 1600)
            XCTAssertEqual(rex.requests.count, 2)
        }
    }

    func testMergedOverlapFiresOnceOnFinalRelease() async throws {
        try await run(merged: true) { monitor, rex in
            try await enable(monitor)
            monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 10, .ready, true))
            monitor.receive(.activity(1, Fixture.down, 20, .ready, true))
            monitor.receive(.activity(1, Fixture.down, 25, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 50, .ready, true))
            XCTAssertNil(monitor.bindings.job)
            monitor.receive(.activity(1, Fixture.up, 80, .ready, false))
            monitor.receive(.activity(1, Fixture.up, 100, .ready, false))
            await monitor.bindings.job?.value
            XCTAssertEqual(rex.requests, [F.one])
        }
    }

    func testForeignRouteDisqualifiesTapInEitherReleaseOrderWithoutPoisoningTheNextTap() async throws {
        for merged in [false, true] {
            for assignedFirst in [false, true] {
                try await run(merged: merged) { monitor, rex in
                    try await enable(monitor)
                    let foreign = "SA_99"
                    @MainActor func send(_ route: String, _ down: Bool, _ time: Int, held: Bool = true) {
                        monitor.receive(.activity(1, .edge(route: route, down: down), time, .ready, held))
                    }
                    send("SA_1", true, 10)
                    if merged { send("SA_2", true, 15) }
                    send(foreign, true, 20)
                    send(foreign, true, 21)
                    if merged { send("SA_2", false, 25) }
                    send(assignedFirst ? "SA_1" : foreign, false, 30)
                    send(assignedFirst ? foreign : "SA_1", false, 40, held: false)
                    await monitor.bindings.job?.value
                    XCTAssertTrue(rex.requests.isEmpty)
                    XCTAssertEqual(monitor.session.completed, 1, "Keep physical pair counts separate from action eligibility")
                    await tap(monitor, at: 100)
                    XCTAssertEqual(rex.requests, [F.one])
                }
            }
        }
    }

    func testUnmatchedContactAlreadyDownDoesNotArmOrCancelTheNextIndependentTap() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            monitor.receive(.activity(1, .edge(route: "SA_99", down: true), 10, .ready, true))
            monitor.receive(.activity(1, Fixture.down, 20, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_99", down: false), 30, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 40, .ready, false))
            await monitor.bindings.job?.value
            XCTAssertTrue(rex.requests.isEmpty)
            await tap(monitor, at: 50)
            XCTAssertEqual(rex.requests, [F.one])
        }
    }

    func testInterferenceAlsoCancelsLocalRehearsal() async throws {
        try await run { monitor, _ in
            monitor.test(F.first)
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_99", down: true), 20, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_99", down: false), 30, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 40, .ready, false))
            XCTAssertEqual(monitor.rehearsal.state, .idle)
            XCTAssertEqual(monitor.rehearsal.cancelled, 1)
            XCTAssertEqual(monitor.rehearsal.taps, 0)
            XCTAssertNil(monitor.rehearsal.deadline)
        }
    }

    func testChordAndMidPressLayerChangeDoNothing() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 15, .ready, true))
            monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 19, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 20, .ready, false))
            XCTAssertNil(monitor.bindings.job)
            monitor.receive(.activity(1, Fixture.down, 30, .ready, true))
            monitor.receive(.activity(1, .layer(Fixture.second), 40, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 70, .ready, false))
            XCTAssertNil(monitor.bindings.job)
            XCTAssertTrue(rex.requests.isEmpty)
        }
    }

    func testStopReconnectTestingBrowseSettingsAndOwnerLossDisarm() async throws {
        let events: [(PadMonitor) -> Void] = [
            { $0.stop() }, { $0.setBrowsing(true) }, { $0.openSettings() }, { $0.test(F.first) },
            { $0.receive(.link(.waiting)) }, { $0.receive(.link(.otherController)) },
            { $0.receive(.activity(1, nil, 10, .layoutChanged, false)) },
            { $0.receive(.activity(1, .invalidLayer, 10, .ready, false)) }
        ]
        for event in events {
            try await run { monitor, rex in
                try await enable(monitor)
                event(monitor)
                XCTAssertFalse(monitor.bindings.enabled)
                await tap(monitor)
                XCTAssertTrue(rex.requests.isEmpty)
            }
        }
        try await run { monitor, rex in
            try await enable(monitor)
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            monitor.receive(.link(.waiting))
            monitor.receive(.connected(2, .usb, .success(try Fixture.layout())))
            monitor.receive(.activity(2, .layer(Fixture.first), 20, .ready, false))
            monitor.receive(.activity(1, Fixture.up, 30, .ready, false))
            monitor.receive(.activity(2, Fixture.up, 35, .ready, false))
            XCTAssertFalse(monitor.bindings.enabled)
            XCTAssertTrue(rex.requests.isEmpty)
        }
    }

    func testStaleReviewAndMutationBetweenDownAndUpCannotDispatch() async throws {
        try await run { monitor, rex in
            let old = try await monitor.prepareBindings()
            monitor.setBrowsing(true)
            monitor.setBrowsing(false)
            let stale = await monitor.enableBindings(old)
            XCTAssertFalse(stale)
            rex.duringDiscovery = { monitor.setEditing(true) }
            do { _ = try await monitor.prepareBindings(); XCTFail("Accepted stale review") } catch {}
            rex.duringDiscovery = nil
            monitor.setEditing(false)
            try await enable(monitor)
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            try Data("{}".utf8).write(to: monitor.settingsURL, options: .atomic)
            monitor.receive(.activity(1, Fixture.up, 45, .ready, false))
            await monitor.bindings.job?.value
            XCTAssertFalse(monitor.bindings.enabled)
            XCTAssertTrue(rex.requests.isEmpty)
        }
    }

    func testMissingAgentSkippedAndFailureDoesNotRetry() async throws {
        try await run { monitor, rex in
            rex.available = []
            let missing = try await monitor.prepareBindings()
            XCTAssertEqual(missing.count, 0)
            XCTAssertFalse(monitor.canEnable(missing))
            rex.available = [F.one]
            try await enable(monitor)
            XCTAssertEqual(monitor.bindings.active.map(\.target), [F.one.reference])
            await tap(monitor, 2)
            XCTAssertTrue(rex.requests.isEmpty)
            rex.failure = .refused("Remote Control is off")
            await tap(monitor, at: 140)
            XCTAssertFalse(monitor.bindings.enabled)
            XCTAssertEqual(monitor.bindings.result, .failed(try XCTUnwrap(rex.failure).localizedDescription))
            await tap(monitor, at: 260)
            XCTAssertEqual(rex.requests, [F.one])
        }
    }

    func testMissingRexTargetWithdrawsOnlyItsApproval() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.failure = .missing
            await tap(monitor)
            XCTAssertEqual(monitor.bindings.active.map(\.target), [F.two.reference])
            XCTAssertEqual(monitor.preferences.bindings.map(\.target), [F.one.reference, F.two.reference])
            XCTAssertEqual(monitor.bindings.result, .failed(RexProblem.missing.localizedDescription))

            rex.failure = nil
            await tap(monitor, at: 200)
            await tap(monitor, 2, at: 400)
            XCTAssertEqual(rex.requests, [F.one, F.two])
            XCTAssertEqual(monitor.bindings.result, .focused(F.two.title))
        }
    }

    func testUnverifiedRexClientWithdrawsAllItsApprovals() async throws {
        for failure in [RexProblem.clientChanged, .unverified] {
            try await run { monitor, rex in
                try await enable(monitor)
                rex.failure = failure
                await tap(monitor)
                XCTAssertFalse(monitor.bindings.enabled)
                XCTAssertEqual(monitor.bindings.result, .failed(failure.localizedDescription))

                rex.failure = nil
                await tap(monitor, 2, at: 400)
                XCTAssertEqual(rex.requests, [F.one])
            }
        }
    }

    func testFocusUsesApprovedTitleForTheExactTarget() async throws {
        try await run { monitor, rex in
            rex.paneLabels = [F.one: "First project", F.two: "Second project"]
            try await enable(monitor)
            XCTAssertEqual(monitor.bindings.title(for: F.one.reference), "First project")
            XCTAssertEqual(monitor.bindings.title(for: F.two.reference), "Second project")

            await tap(monitor, 2)
            XCTAssertEqual(monitor.bindings.result, .focused("Second project"))

            monitor.bindings.pause()
            XCTAssertEqual(monitor.bindings.title(for: F.one.reference), F.one.title)
        }
    }

    func testConfirmedBackgroundSelectionDoesNotResendOrDisableTheNextKey() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.selection = .inBackground
            await tap(monitor, duration: 194)
            XCTAssertEqual(rex.requests, [F.one])
            XCTAssertTrue(monitor.bindings.enabled)
            XCTAssertEqual(monitor.bindings.result, .selectedInBackground(F.one.title))
            rex.selection = .frontmost
            await tap(monitor, 2, at: 400)
            XCTAssertEqual(rex.requests, [F.one, F.two])
            XCTAssertEqual(monitor.bindings.result, .focused(F.two.title))
            XCTAssertEqual(monitor.outcomes.counts.foreground, 1)
            XCTAssertEqual(monitor.outcomes.counts.background, 1)
        }
    }

    func testNoQueueAndNoLateSuccessAfterPause() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.duringFocus = {
                monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 120, .ready, true))
                monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 140, .ready, false))
                XCTAssertEqual(monitor.bindings.result, .busy)
                monitor.bindings.pause()
            }
            await tap(monitor)
            XCTAssertEqual(rex.requests, [F.one])
            XCTAssertNil(monitor.bindings.result)
            XCTAssertFalse(monitor.bindings.enabled)
        }
    }
}

extension BindingServiceTests {
    func testCyclingLayersWhileAnActionDrainsCannotStartAnotherAction() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.duringFocus = {
                rex.duringFocus = nil
                monitor.receive(.activity(1, .layer(Fixture.second), 135, .ready, false))
                monitor.receive(.activity(1, .layer(Fixture.first), 250, .ready, false))
                monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 280, .ready, true))
                monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 350, .ready, false))
                XCTAssertEqual(monitor.bindings.result, .busy)
            }
            await tap(monitor)
            await monitor.bindings.job?.value
            XCTAssertEqual(rex.requests.count, 1)
        }
    }

    func testLayerChangeDuringUnverifiedActionRequiresFreshReview() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.duringFocus = {
                rex.duringFocus = nil
                monitor.receive(.activity(1, .layer(Fixture.second), 135, .ready, false))
            }
            rex.failure = .unverified
            await tap(monitor)
            XCTAssertFalse(monitor.bindings.enabled)
            rex.failure = nil
            monitor.receive(.activity(1, .layer(Fixture.first), 250, .ready, false))
            await tap(monitor, 2, at: 280)
            XCTAssertEqual(rex.requests.count, 1)
        }
    }

    func testAnOldUnverifiedCallCannotRevokeANewApproval() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            rex.duringFocus = {
                rex.duringFocus = nil
                monitor.bindings.pause()
                await Task { @MainActor in
                    do { try await self.enable(monitor) }
                    catch { XCTFail("Could not review the new assignments: \(error)") }
                }.value
                XCTAssertTrue(monitor.bindings.enabled)
                XCTAssertNotNil(monitor.bindings.job)
            }
            rex.failure = .unverified
            await tap(monitor)
            XCTAssertTrue(monitor.bindings.enabled)
            XCTAssertNil(monitor.bindings.result)
            XCTAssertNil(monitor.bindings.job)
            rex.failure = nil
            await tap(monitor, 2, at: 250)
            XCTAssertEqual(rex.requests, [F.one, F.two])
        }
    }

    func testCancelledBeforeAdmissionReleasesBusySlotWithoutRunning() async throws {
        try await run { monitor, rex in
            try await enable(monitor)
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 120, .ready, false))
            let pending = try XCTUnwrap(monitor.bindings.job)
            monitor.receive(.activity(1, .layer(Fixture.second), 200, .ready, false))
            await pending.value
            XCTAssertNil(monitor.bindings.job)
            XCTAssertTrue(rex.requests.isEmpty)
            monitor.receive(.activity(1, .layer(Fixture.first), 300, .ready, false))
            await tap(monitor, 2, at: 400)
            XCTAssertEqual(rex.requests, [F.two])
        }
    }

    func testAVisuallyEquivalentProgramCannotReplaceThePinnedIdentifier() async throws {
        try await run { monitor, rex in
            let old = F.one
            func withProgram(_ program: String) -> RexTarget {
                .init(hostID: old.hostID, sessionID: old.sessionID, windowID: old.windowID,
                      blockID: old.blockID, program: program)
            }
            let saved = withProgram("program-\u{212a}")
            let fresh = withProgram("program-K")
            var preferences = monitor.preferences
            XCTAssertTrue(preferences.bind(saved.reference, to: F.first, in: try Fixture.layout()))
            let didSave = await monitor.savePreferences(preferences, revision: monitor.settingsRevision)
            XCTAssertTrue(didSave)
            rex.available = [fresh]
            let review = try await monitor.prepareBindings()
            XCTAssertEqual(review.count, 0)
            XCTAssertFalse(monitor.canEnable(review))
            XCTAssertTrue(rex.requests.isEmpty)
        }
    }
}
