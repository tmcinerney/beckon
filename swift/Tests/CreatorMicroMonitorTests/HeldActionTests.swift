import BeckonActions
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class RecordingHold: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, trigger: trigger)
    }
    let id = ActionID(rawValue: "example.hold")!
    let trigger = ActionTrigger.hold
    let name = "Recording test"
    let disclosure = "Test down and up"
    let emptyMessage = "No test device"
    var disabled: String?
    var temporarilyBusy = false
    var reminder: String?
    var failureOnDown = false
    var failureOnUp = false
    var events = [String]()
    enum Failure: Error, TransientActionError {
        case down, up, busy
        var transient: Bool { self == .busy }
    }

    var reference: ActionReference { ActionReference(action: id, parameters: ["key": "one"]) }
    func title(for target: ActionReference) -> String? { target == reference ? "Test hold" : nil }
    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        [AvailableAction(id: reference, detail: "Test", state: "", help: "", disabledReason: disabled,
                         releaseReminder: reminder, beginHold: { [self] in
            if temporarilyBusy { throw Failure.busy }
            if failureOnDown { throw Failure.down }
            events.append("down")
            return { [self] in
                events.append("up")
                if failureOnUp { throw Failure.up }
            }
        })]
    }
}

@MainActor
final class HeldActionTests: XCTestCase {
    private let clock = ManualContactClock()
    private let hold = RecordingHold()
    private var monitor: PadMonitor!
    private var root: URL!
    private var store: PadPreferenceStore!
    private var time = 0

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        store = PadPreferenceStore(url: root.appending(path: "layout.json"))
        monitor = PadMonitor(store: store, holdTimer: clock.timer, providers: [hold]) { _ in NoLayerWritesFeed() }
    }

    override func tearDown() async throws {
        monitor?.stop()
        monitor = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func prepare(merged: Bool = true) async throws -> BindingReview {
        let layout = try Fixture.layout()
        var value = PadPreferences()
        if merged { value.wideCaps = [try XCTUnwrap(KeyPair(1, 2))] }
        XCTAssertTrue(value.bind(hold.reference, to: .init(position: Fixture.first, number: 1), in: layout, trigger: .hold))
        _ = try store.save(value, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        return try await monitor.prepareBindings()
    }

    private func enable(merged: Bool = true) async throws {
        let review = try await prepare(merged: merged)
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
    }

    private func edge(_ number: Int, _ down: Bool, otherHeld: Bool = false) {
        time += 15
        monitor.receive(.activity(1, .edge(route: "SA_\(number)", down: down), time, .ready, down || otherHeld))
    }

    func testWideContactBeginsImmediatelyAndEndsOnlyOnFinalRelease() async throws {
        try await enable()
        edge(2, true)
        await monitor.bindings.job?.value
        XCTAssertEqual(hold.events, ["down"])
        edge(1, true)
        edge(2, false, otherHeld: true)
        XCTAssertEqual(hold.events, ["down"])
        edge(1, false)
        edge(2, false)
        XCTAssertEqual(hold.events, ["down", "up"])
        XCTAssertEqual(monitor.session.completed, 1)
    }

    func testRepeatedDownOnSameSwitchInterruptsExactlyOnceAndCannotRestartUntilLifted() async throws {
        try await enable()
        edge(2, true)
        await monitor.bindings.job?.value
        edge(1, true)
        XCTAssertEqual(hold.events, ["down"])
        edge(2, true)
        XCTAssertEqual(hold.events, ["down", "up"])
        edge(2, false, otherHeld: true)
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up"])
        edge(1, true)
        await monitor.bindings.job?.value
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up", "down", "up"])
    }

    func testCancelledDeadlineCannotEndANewHoldAndSecondSwitchCannotExtendIt() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        edge(1, false)
        let first = try XCTUnwrap(clock.cancelled.first)
        edge(2, true)
        await monitor.bindings.job?.value
        try clock.deliverCancelled(at: first)
        edge(1, true)
        edge(2, false, otherHeld: true)
        XCTAssertEqual(clock.deadlines.count, 2)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertEqual(hold.events, ["down", "up", "down"])
        hold.failureOnUp = true
        clock.advance(to: .max)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNil(monitor.bindings.heldKey)
        let notice = try XCTUnwrap(monitor.bindings.releaseNotice)
        XCTAssertTrue(notice.contains("10-minute") && notice.contains(RecordingHold.Failure.up.localizedDescription))
        edge(1, false)
        monitor.stop()
        XCTAssertEqual(hold.events, ["down", "up", "down", "up"])
    }

    func testTheOtherSideCanJoinBeforeAuthorizationWithoutCancelling() async throws {
        try await enable()
        edge(1, true)
        edge(2, true)
        edge(1, false, otherHeld: true)
        await monitor.bindings.job?.value
        XCTAssertEqual(hold.events, ["down"])
        edge(2, false)
        XCTAssertEqual(hold.events, ["down", "up"])
    }

    func testNoLateDownAfterReleaseOrPendingCancellation() async throws {
        try await enable()
        edge(1, true)
        edge(1, false)
        await monitor.bindings.job?.value
        XCTAssertTrue(hold.events.isEmpty)
        edge(1, true)
        monitor.stop()
        await monitor.bindings.job?.value
        XCTAssertTrue(hold.events.isEmpty)
    }

    func testHeldOutputReleasedOnDisconnectAndLateReleaseIgnored() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        monitor.receive(.link(.waiting))
        XCTAssertTrue(monitor.bindings.releaseNotice?.contains("Recording test") == true)
        monitor.receive(.connected(2, .usb, .success(try Fixture.layout())))
        edge(1, false)
        monitor.stop()
        XCTAssertEqual(hold.events, ["down","up"])
        XCTAssertFalse(monitor.bindings.enabled)
    }

    func testLayerChangeReleasesWithoutSendingAnActionOnTheNewLayer() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        monitor.receive(.activity(1, .layer(Fixture.second), 200, .ready, true, source: .sensor))
        XCTAssertEqual(hold.events, ["down", "up"])
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up"])
    }

    func testOverlappingForeignContactReleasesAndCannotBecomeANewPress() async throws {
        try await enable(merged: false)
        edge(1, true)
        await monitor.bindings.job?.value
        edge(2, true)
        XCTAssertEqual(hold.events, ["down", "up"])
        edge(2, false, otherHeld: true)
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up"])
    }

    func testPauseClosesOutputAndUnverifiedReleaseDisarmsTheProvider() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        hold.failureOnUp = true
        edge(1, false)
        XCTAssertFalse(monitor.bindings.enabled)
        guard case .failed = monitor.bindings.result else { return XCTFail("Expected a release warning") }
        XCTAssertEqual(monitor.outcomes.counts.holds, 1)
        XCTAssertEqual(monitor.outcomes.counts.releases, 0)
        XCTAssertEqual(monitor.outcomes.counts.failures, 1)
        monitor.bindings.pause()
        XCTAssertEqual(hold.events, ["down","up"])
    }

    func testModifierConflictSkipsOneAttemptWithoutRevokingUnrelatedApprovals() async throws {
        try await enable()
        hold.temporarilyBusy = true
        edge(1, true)
        await monitor.bindings.job?.value
        edge(1, false)
        XCTAssertTrue(hold.events.isEmpty)
        XCTAssertTrue(monitor.bindings.enabled)
        hold.temporarilyBusy = false
        edge(1, true)
        await monitor.bindings.job?.value
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up"])
    }

    func testInterruptedHoldKeepsProviderReminderUntilAcknowledged() async throws {
        hold.reminder = "Check recording"
        try await enable()
        edge(2, true)
        await monitor.bindings.job?.value
        monitor.receive(.link(.waiting))
        monitor.stop()
        XCTAssertEqual(monitor.bindings.releaseNotice, "Check recording")
        monitor.bindings.dismissNotice()
        XCTAssertNil(monitor.bindings.releaseNotice)
    }

    func testClearingActivityWhileHeldCannotSwallowARequiredRelease() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        monitor.resetCounts()
        XCTAssertTrue(monitor.session.keyHeld)
        edge(1, false)
        XCTAssertEqual(hold.events, ["down", "up"])
        XCTAssertNil(monitor.bindings.heldKey)
        monitor.resetCounts()
        XCTAssertEqual(monitor.session.completed, 0)
    }

    func testNoKeyUpIfDownFails() async throws {
        try await enable()
        hold.failureOnDown = true
        edge(1, true)
        await monitor.bindings.job?.value
        edge(1, false)
        XCTAssertTrue(hold.events.isEmpty)
        XCTAssertFalse(monitor.bindings.enabled)
    }

    func testWrongGestureInSavedFileCannotBecomeHeldAction() async throws {
        let layout = try Fixture.layout()
        var value = PadPreferences()
        XCTAssertTrue(value.bind(hold.reference, to: .init(position: Fixture.first, number: 1), in: layout))
        _ = try store.save(value, replacing: store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .usb, .success(layout)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        let review = try await monitor.prepareBindings()
        XCTAssertEqual(review.count, 0)
        XCTAssertFalse(monitor.canEnable(review))
        XCTAssertTrue(hold.events.isEmpty)
    }

    func testPortableHoldKeepsGestureAndRejectsTapForSameAction() async throws {
        let raw = Data(#"{"entries":[{"action":"example.hold","gesture":"hold","keys":[1]}]}"#.utf8)
        let draft = try JSONDecoder().decode(LayerDraft.self, from: raw)
        let layout = try Fixture.layout()
        var prefs = PadPreferences()
        let fake = AvailableAction(id: hold.reference, detail: "", state: "", help: "") { .completed }
        XCTAssertFalse(draft.remap(key: 1, to: fake.choice, on: Fixture.first, in: layout, editing: &prefs))
        let choices = try await hold.discover()
        let choice = try XCTUnwrap(choices.first?.choice)
        XCTAssertTrue(draft.remap(key: 1, to: choice, on: Fixture.first, in: layout, editing: &prefs))
        let data = try JSONEncoder().encode(PadPreferenceDocument(prefs))
        let decoded = try PadPreferenceDocument.decode(data)
        XCTAssertEqual(decoded, prefs)
        XCTAssertEqual(try LayerDraft(exporting: Fixture.first, from: decoded), draft)
        XCTAssertTrue(hold.events.isEmpty)
    }

    func testDisabledSetupIsAssignableButCannotBeArmed() async throws {
        hold.disabled = "Open the application first."
        let review = try await prepare()
        XCTAssertEqual(review.count, 0)
        XCTAssertFalse(monitor.canEnable(review))
        XCTAssertEqual(review.unavailable, ["Open the application first."])
    }

    func testPausingSettingsOrShutdownReleasesExactlyOnce() async throws {
        try await enable()
        edge(1, true)
        await monitor.bindings.job?.value
        monitor.openSettings()
        XCTAssertEqual(hold.events, ["down", "up"])
        await monitor.shutdown()
        XCTAssertEqual(hold.events, ["down", "up"])
    }
}
