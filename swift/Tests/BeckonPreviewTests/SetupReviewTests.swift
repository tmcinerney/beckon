import AppKit
import BeckonActions
import RexFocus
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class SetupReviewTests: XCTestCase, OffscreenControls {
    func testInspectorSaveAppliesOneGestureChangeAndKeepsItOnRelaunch() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.preview.monitor
        let original = monitor.profileBindings
        let verified = try await monitor.prepareBindings()
        let active = await monitor.enableBindings(verified, includeLayerSettings: true, remember: true)
        XCTAssertTrue(active)
        let window = OffscreenWindow(PreviewWindow(monitor: monitor)
            .environment(\.accessibilityEnabled, true), size: .init(width: 858, height: 640))
        defer { window.close() }
        try await window.settle()
        try await press("Edit binding for key 1", .button, in: window)
        try await window.pick("Double tap")
        try window.captureFixture("verified-edit")
        XCTAssertFalse(text(in: window.host).contains("Save & Review…"))
        try await press("Save", .button, in: window)
        try await window.waitUntil("the saved edit to be verified before relaunch") {
            !monitor.editing && monitor.recovery.remembered && monitor.bindings.active.count == original.count
        }
        XCTAssertFalse(monitor.editing)
        XCTAssertFalse(monitor.recovery.reviewing)
        XCTAssertTrue(monitor.recovery.remembered)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        XCTAssertEqual(monitor.profileBindings.first?.gesture, .doubleTap)
        XCTAssertEqual(monitor.profileBindings.last, original.last)
        monitor.stop()
        let (relaunched, _) = try await fixture.relaunch()
        defer { relaunched.stop() }
        XCTAssertEqual(relaunched.profileBindings.first?.gesture, .doubleTap)
        XCTAssertEqual(relaunched.bindings.active.count, 2)
        XCTAssertTrue(relaunched.layerActionsReady)
        fixture.assertNoActionsRan()
    }

    func testOneSetupConfirmationKeepsTapAndHoldWithoutASecondOptIn() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.preview.monitor
        let review = makeReview(monitor)
        defer { review.close() }
        try await review.settle()

        let labels = text(in: review.host)
        for expected in ["Key 1 · Tap", "Keys 11 + 12 · Hold", fixture.rex.destinations[0].title,
                         fixture.hold.name, RexActions(fixture.rex).disclosure, fixture.hold.disclosure,
                         "Layer order · On pad 1", "Follow linked apps"] {
            XCTAssertTrue(labels.contains { $0.contains(expected) }, "Missing '\(expected)' in \(labels)")
        }
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNil(fixture.approvals.current)
        XCTAssertFalse(labels.contains("Resume this setup automatically on this Mac"))
        XCTAssertTrue(labels.contains { $0.contains("for this connection") })
        XCTAssertEqual(try control("Use keys only", .button, review.host).isAccessibilityEnabled?(), true)

        try await approve(in: review)
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        XCTAssertTrue(monitor.recovery.remembered)
        XCTAssertNotNil(fixture.approvals.current)
        review.close()

        monitor.receive(.link(.waiting))
        fixture.preview.connect(2)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        XCTAssertTrue(fixture.preview.feed.selections.isEmpty)

        monitor.stop()
        let (relaunched, feed) = try await fixture.relaunch()
        defer { relaunched.stop() }
        XCTAssertTrue(relaunched.layerActionsReady)
        XCTAssertEqual(relaunched.bindings.active.count, 2)

        let delegate = menuDelegate(relaunched)
        let menu = delegate.serviceMenu
        let forget = try XCTUnwrap(menu.item(withTitle: "Forget setup approval"))
        XCTAssertFalse(forget.isHidden)
        menu.performActionForItem(at: menu.index(of: forget))
        XCTAssertTrue(forget.isHidden)
        XCTAssertFalse(relaunched.bindings.enabled)
        XCTAssertFalse(relaunched.mappingConfirmed)
        XCTAssertNil(fixture.approvals.current)
        relaunched.receive(.link(.waiting))
        fixture.attach(relaunched, feed: feed, token: 2)
        await relaunched.recovery.job?.value
        XCTAssertFalse(relaunched.bindings.enabled)
        XCTAssertFalse(relaunched.mappingConfirmed)
        XCTAssertTrue(feed.selections.isEmpty)
        fixture.assertNoActionsRan()
    }

    func testMenuCanRecheckASkippedAppWithoutLaunchingItOrPostingAnyEvent() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.preview.monitor
        let review = try await monitor.prepareBindings()
        let approved = await monitor.enableBindings(review, includeLayerSettings: true, remember: true)
        XCTAssertTrue(approved)
        let delegate = menuDelegate(monitor)
        let menu = delegate.serviceMenu
        let retry = try XCTUnwrap(menu.item(withTitle: "Retry unavailable keys"))
        XCTAssertTrue(retry.isHidden)
        fixture.hold.available = false
        monitor.receive(.link(.waiting))
        fixture.preview.connect(2)
        await monitor.recovery.job?.value
        delegate.menuNeedsUpdate(menu)
        XCTAssertFalse(retry.isHidden)
        XCTAssertEqual(monitor.bindings.active.count, 1)
        fixture.hold.available = true
        menu.performActionForItem(at: menu.index(of: retry))
        await monitor.recovery.job?.value
        delegate.menuNeedsUpdate(menu)
        XCTAssertTrue(retry.isHidden)
        XCTAssertEqual(monitor.bindings.active.count, 2)
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertTrue(monitor.recovery.remembered)
        fixture.assertNoActionsRan()
    }

    func testPauseFromMenuForgetsTheReceiptBeforeRelaunch() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.preview.monitor
        let review = makeReview(monitor)
        defer { review.close() }
        try await approve(in: review)
        review.close()

        let delegate = menuDelegate(monitor)
        let menu = delegate.serviceMenu
        let pause = try XCTUnwrap(menu.item(withTitle: "Pause bindings"))
        let forget = try XCTUnwrap(menu.item(withTitle: "Forget setup approval"))
        XCTAssertFalse(pause.isHidden)
        XCTAssertFalse(forget.isHidden)
        menu.performActionForItem(at: menu.index(of: pause))
        XCTAssertTrue(pause.isHidden)
        XCTAssertTrue(forget.isHidden)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNil(fixture.approvals.current)

        monitor.stop()
        let (relaunched, feed) = try await fixture.relaunch()
        defer { relaunched.stop() }
        XCTAssertFalse(relaunched.bindings.enabled)
        XCTAssertFalse(relaunched.mappingConfirmed)
        XCTAssertFalse(relaunched.recovery.remembered)
        XCTAssertTrue(feed.selections.isEmpty)
        fixture.assertNoActionsRan()
    }

    func testChangedFingerprintRejectsRememberedApprovalBeforeEnablingAnything() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.preview.monitor
        let review = makeReview(monitor)
        defer { review.close() }
        try await selectApprovals(in: review)

        fixture.preview.feed.approvalIdentity = PadFingerprint(product: 0x8297, serial: "different-fixture-pad")
        try await press("Use this setup", .button, in: review)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.recovery.remembered)
        XCTAssertNil(fixture.approvals.current)
        XCTAssertTrue(text(in: review.host).contains { $0.contains("Check the pad and settings") })
        XCTAssertNotNil(try control("Review again", .button, review.host))
        fixture.assertNoActionsRan()
    }

    func testUnavailableHoldIsExplainedAndCannotBeAutomaticallyResumed() async throws {
        let fixture = try await SetupFixture()
        defer { fixture.remove() }
        fixture.hold.available = false
        let monitor = fixture.preview.monitor
        let review = makeReview(monitor)
        defer { review.close() }
        try await review.settle()

        let labels = text(in: review.host)
        XCTAssertTrue(labels.contains { $0.contains("Unavailable · skipped") })
        XCTAssertTrue(labels.contains { $0.contains(fixture.hold.emptyMessage) })
        XCTAssertFalse(labels.contains { $0.contains(fixture.hold.disclosure) })
        XCTAssertFalse(labels.contains { $0.contains("Resume this setup automatically on this Mac") })
        try await press("Enable 1 available binding", .button, in: review)
        XCTAssertEqual(monitor.bindings.active.map(\.id.number), [1])
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertNil(fixture.approvals.current)
        fixture.assertNoActionsRan()
    }

    private func makeReview(_ monitor: PadMonitor) -> OffscreenWindow<some View> {
        OffscreenWindow(ReviewBindings(monitor: monitor, close: {}).environment(\.accessibilityEnabled, true),
                        size: .init(width: 528, height: 510), style: .titled)
    }

    private func selectApprovals(in review: OffscreenWindow<some View>) async throws {
        try await review.settle()
        try await press("I checked the order. Enable app linking.", .checkBox, in: review)
        XCTAssertTrue(text(in: review.host).contains { $0.contains("after restart or reconnect") })
    }

    private func approve(in review: OffscreenWindow<some View>) async throws {
        try await selectApprovals(in: review)
        try await press("Use this setup", .button, in: review)
    }

    private func menuDelegate(_ monitor: PadMonitor) -> PreviewDelegate {
        let launch = PreviewLaunchPreferences(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected preference change") })
        let login = PreviewLoginItem(eligibilityProblem: { "Isolated test" },
                                     status: { XCTFail("Unexpected login status read"); return .notRegistered },
                                     register: { XCTFail("Unexpected login registration") },
                                     unregister: { XCTFail("Unexpected login unregistration") },
                                     openSettings: { XCTFail("Unexpected System Settings request") })
        return PreviewDelegate(monitor: monitor, launchPreferences: launch, loginItem: login)
    }
}

@MainActor
private final class SetupFixture {
    let suite = "beckon.setup-review.tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let approvals: LocalApprovalStore
    let preview: PreviewFixture
    let rex = PreviewRex()
    let hold = SetupHoldProvider()
    let identity = PadFingerprint(product: 0x8297, serial: "fixture-review-pad")

    init() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        approvals = LocalApprovalStore(defaults: defaults)
        preview = try PreviewFixture(rex: rex, otherProviders: [hold], approvals: approvals)
        preview.feed.approvalIdentity = identity
        let choice = try await ActionLibrary([hold]).discover().groups.first?.options.first
        var prefs = PadPreferences.initial
        prefs.setFollowing(true, layout: preview.layout)
        XCTAssertTrue(prefs.bind(rex.destinations[0].reference, to: .init(position: PreviewFixture.first, number: 1),
                                 in: preview.layout))
        XCTAssertTrue(prefs.bind(try XCTUnwrap(choice), to: .init(position: PreviewFixture.first, number: 11),
                                 in: preview.layout))
        _ = try preview.store.save(prefs, replacing: preview.store.load())
        await preview.monitor.loadPreferences()
        preview.monitor.start()
        preview.connect(1)
    }

    func relaunch() async throws -> (PadMonitor, PreviewFeed) {
        let reopened = LocalApprovalStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let feed = PreviewFeed()
        feed.approvalIdentity = identity
        let monitor = PadMonitor(store: preview.store, providers: [RexActions(rex), hold], approvals: reopened) { _ in feed }
        monitor.startListening()
        attach(monitor, feed: feed, token: 1)
        for _ in 0..<50 where monitor.settingsBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(monitor.settingsBusy)
        await monitor.recovery.job?.value
        return (monitor, feed)
    }

    func attach(_ monitor: PadMonitor, feed: PreviewFeed, token: UInt64) {
        feed.approvalConnection = token
        monitor.receive(.connected(token, .bluetooth, .success(preview.layout)))
        monitor.receive(.activity(token, .layer(PreviewFixture.first), 0, .ready, false))
    }

    func assertNoActionsRan(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rex.focused.isEmpty, file: file, line: line)
        XCTAssertTrue(hold.events.isEmpty, file: file, line: line)
        XCTAssertTrue(preview.feed.selections.isEmpty, file: file, line: line)
    }

    func remove() {
        preview.remove()
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class SetupHoldProvider: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, trigger: trigger)
    }
    let id = ActionID(rawValue: "fixture.setup-hold")!
    let trigger = ActionTrigger.hold
    let name = "Example push-to-talk"
    let disclosure = "The test action stays held until the merged key releases."
    let emptyMessage = "The fixture app is unavailable."
    var available = true
    private(set) var events = [String]()

    private var reference: ActionReference { .init(action: id, parameters: ["destination": "fixture-hold"]) }
    func title(for target: ActionReference) -> String? { target == reference ? name : nil }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        guard available else { return [] }
        return [AvailableAction(id: reference, detail: "Hold example", state: "Ready", help: name, beginHold: {
            self.events.append("began")
            return { self.events.append("released") }
        })]
    }
}
