import BeckonActions
import XCTest
@testable import CreatorMicroMonitor

@MainActor
private final class TrustedFeed: PadFeed {
    var identity = PadFingerprint(product: 0x8297, serial: "test-pad")
    var current: UInt64 = 1
    var valid = true
    var revoke: (() -> Void)?

    func fingerprint(connection: UInt64) async -> PadFingerprint? {
        connection == current ? identity : nil
    }

    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        guard await consent(), current == check.connection else { return false }
        revoke?()
        return valid
    }

    nonisolated func select(_ request: LayerSelection) { XCTFail("Reactivation moved the pad") }
}

@MainActor
final class ActionRecoveryTests: XCTestCase {
    private let defaultsKey = "recovery.test.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: defaultsKey)!
    private lazy var approvals = LocalApprovalStore(defaults: defaults)
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private lazy var store = PadPreferenceStore(url: folder.appending(path: "layout.json"))
    private let clock = ManualContactClock()
    private let shortcut = RecordingHold()
    private let feed = TrustedFeed()
    private var layout: InputLayout!
    private var monitor: PadMonitor!

    override func setUp() async throws {
        try await super.setUp()
        layout = try Fixture.layout()
        var prefs = PadPreferences()
        prefs.setFollowing(true, layout: layout)
        prefs.setKeyLighting(.presses, for: .bluetooth, layout: layout)
        XCTAssertTrue(prefs.bind(shortcut.reference, to: .init(position: Fixture.first, number: 1),
                                 in: layout, trigger: .hold))
        _ = try store.save(prefs, replacing: store.load())
        monitor = makeMonitor()
        await monitor.loadPreferences()
        monitor.start()
        connect(1)
    }

    override func tearDown() async throws {
        monitor?.stop()
        monitor = nil
        defaults.removePersistentDomain(forName: defaultsKey)
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    private func makeMonitor() -> PadMonitor {
        PadMonitor(store: store, holdTimer: clock.timer, providers: [shortcut], approvals: approvals) { [feed] _ in feed }
    }

    private func connect(_ token: UInt64, transport: Transport = .bluetooth, held: Bool = false) {
        feed.current = token
        monitor.receive(.connected(token, transport, .success(layout)))
        monitor.receive(.activity(token, .layer(Fixture.first), 0, .ready, held))
    }

    private func approve() async throws {
        let review = try await monitor.prepareBindings()
        XCTAssertTrue(review.canRemember)
        let enabled = await monitor.enableBindings(review, includeLayerSettings: true, remember: true)
        XCTAssertTrue(enabled)
        XCTAssertTrue(monitor.recovery.remembered)
        XCTAssertNotNil(approvals.current)
        XCTAssertTrue(monitor.layerActionsReady)
    }

    func testFirstKeyOnAnEmptyProfileIsUsableAfterRestartAndOnlyOnThisPad() async throws {
        monitor.stop()
        _ = try store.save(PadPreferences(), replacing: store.load())
        monitor = makeMonitor()
        await monitor.loadPreferences()
        monitor.start()
        connect(2)
        XCTAssertTrue(monitor.profileBindings.isEmpty)
        let key = PhysicalKey(position: Fixture.first, number: 1)
        var draft = monitor.preferences
        XCTAssertTrue(draft.bind(shortcut.reference, to: key, in: layout, trigger: .hold))
        monitor.openKeyEditor(key)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        XCTAssertTrue(monitor.canApplyKeyEdit(draft, key: key, revision: revision))
        let result = await monitor.saveKeyEdit(draft, key: key, revision: revision)
        XCTAssertEqual(result, .applied)
        XCTAssertNotNil(approvals.current)
        XCTAssertTrue(monitor.bindings.enabled)
        monitor.stop()
        monitor = makeMonitor()
        await monitor.loadPreferences()
        monitor.start()
        connect(3)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertEqual(monitor.preferences, draft)
        feed.identity = PadFingerprint(product: 0x8297, serial: "different-pad")
        connect(4)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testUnapprovedFileAssignmentIsNeverTreatedAsAnEmptyProfile() async throws {
        monitor.stop()
        var file = PadPreferences()
        let key = PhysicalKey(position: Fixture.first, number: 1)
        XCTAssertTrue(file.bind(shortcut.reference, to: key, in: layout, trigger: .hold))
        _ = try store.save(file, replacing: store.load())
        monitor = makeMonitor()
        await monitor.loadPreferences()
        monitor.start()
        connect(2)
        let pin = try XCTUnwrap(monitor.profileBindings.first)
        var draft = monitor.preferences
        XCTAssertTrue(draft.setLight(.init(color: 0x3377aa), for: .press, on: pin, in: layout))
        monitor.openKeyEditor(key)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        XCTAssertFalse(monitor.canApplyKeyEdit(draft, key: key, revision: revision))
        let result = await monitor.saveKeyEdit(draft, key: key, revision: revision)
        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(try store.load().preferences, file)
        XCTAssertNil(approvals.current)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testSaveReportsWhenTheAppDisappearsDuringEditingAndKeepsTheEdit() async throws {
        try await approve()
        let pin = try XCTUnwrap(monitor.profileBindings.first)
        monitor.openKeyEditor(pin.id)
        var change = monitor.preferences
        XCTAssertTrue(change.setLight(.init(color: 0x3377aa), for: .press, on: pin, in: layout))
        let revision = try XCTUnwrap(monitor.settingsRevision)
        shortcut.disabled = "App closed"
        let result = await monitor.saveKeyEdit(change, key: pin.id, revision: revision)
        XCTAssertEqual(result, .savedForReview)
        XCTAssertEqual(try store.load().preferences, change)
        XCTAssertFalse(monitor.editing)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(monitor.canReviewBindings)
        XCTAssertNil(approvals.current)
        XCTAssertEqual(monitor.recovery.notice, "Key saved. Bindings are paused until you check the setup.")
        shortcut.disabled = nil
        try await approve()
        XCTAssertNil(monitor.recovery.notice)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testOneKeyEditRestoresTheVerifiedSetupWithoutInvokingIt() async throws {
        try await approve()
        let oldApproval = approvals.current
        let pin = try XCTUnwrap(monitor.profileBindings.first)
        var change = monitor.preferences
        XCTAssertTrue(change.setLight(.init(color: 0x3377aa), for: .press, on: pin, in: layout))
        monitor.openKeyEditor(pin.id)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        XCTAssertTrue(monitor.canApplyKeyEdit(change, key: pin.id, revision: revision))
        let result = await monitor.saveKeyEdit(change, key: pin.id, revision: revision)
        XCTAssertEqual(result, .applied)
        XCTAssertFalse(monitor.editing)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertEqual(try store.load().preferences, change)
        XCTAssertNotNil(approvals.current)
        XCTAssertNotEqual(oldApproval, approvals.current)
        monitor.stop()
        monitor = makeMonitor()
        await monitor.loadPreferences()
        monitor.start()
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertEqual(monitor.preferences, change)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testDirectEditCannotApproveOtherKeysOrGlobalSettings() async throws {
        try await approve()
        let pin = try XCTUnwrap(monitor.profileBindings.first)
        let wrong = PhysicalKey(position: pin.id.position, number: 2)
        monitor.openKeyEditor(pin.id)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        var change = monitor.preferences
        XCTAssertTrue(change.setLight(.init(color: 0x3377aa), for: .press, on: pin, in: layout))
        XCTAssertFalse(monitor.canApplyKeyEdit(change, key: wrong, revision: revision))
        change.followApplications.toggle()
        XCTAssertFalse(monitor.canApplyKeyEdit(change, key: pin.id, revision: revision))
        let result = await monitor.saveKeyEdit(change, key: pin.id, revision: revision)
        XCTAssertEqual(result, .rejected)
        XCTAssertNotEqual(try store.load().preferences, change)
        XCTAssertTrue(monitor.editing)
        monitor.setEditing(false)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testChangedIdentityOrPausedSetupCannotInheritActivationFromEditor() async throws {
        try await approve()
        let pin = try XCTUnwrap(monitor.profileBindings.first)
        var change = monitor.preferences
        XCTAssertTrue(change.setLight(.init(color: 0x338877), for: .press, on: pin, in: layout))
        monitor.openKeyEditor(pin.id)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        feed.identity = PadFingerprint(product: 0x8297, serial: "different-pad")
        let result = await monitor.saveKeyEdit(change, key: pin.id, revision: revision)
        XCTAssertEqual(result, .rejected)
        XCTAssertTrue(monitor.editing)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNotEqual(try store.load().preferences, change)
        monitor.pauseBindings()
        XCTAssertFalse(monitor.canApplyKeyEdit(change, key: pin.id, revision: revision))
        monitor.setEditing(false)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testMissingUpReleasesOnceAndRevokesAutomaticRestart() async throws {
        try await approve()
        let before = Int(ProcessInfo.processInfo.systemUptime * 1_000)
        monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
        await monitor.bindings.job?.value
        XCTAssertEqual(shortcut.events, ["down"])
        let deadline = try XCTUnwrap(clock.deadlines.first)
        XCTAssertGreaterThanOrEqual(deadline, before + 600_000)
        XCTAssertLessThanOrEqual(deadline, Int(ProcessInfo.processInfo.systemUptime * 1_000) + 600_000)
        clock.advance(to: deadline - 1)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertEqual(shortcut.events, ["down"])
        clock.advance(to: deadline)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNil(approvals.current)
        XCTAssertFalse(monitor.layerActionsReady)
        XCTAssertTrue(monitor.session.keyHeld, "Don't fabricate a physical release")
        XCTAssertTrue(monitor.bindings.releaseNotice?.contains("10-minute") == true)
        monitor.receive(.activity(1, Fixture.up, 601_000, .ready, false))
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertEqual(shortcut.events, ["down", "up"])
    }

    func testDefaultDoesNotStartOrPersistAnotherConnection() async throws {
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
        XCTAssertNil(approvals.current)
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
    }

    func testExplicitResumeAcrossTransportAndLaunchDoesNotInvokeShortcut() async throws {
        try await approve()
        monitor.receive(.link(.waiting))
        connect(2, transport: .usb)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertTrue(shortcut.events.isEmpty)
        monitor.stop()
        monitor = makeMonitor()
        monitor.startListening()
        connect(1)
        for _ in 0..<200 where monitor.settingsBusy { try await Task.sleep(for: .milliseconds(2)) }
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testReconnectDuringReviewCannotRestoreBeforeTheUserEnables() async throws {
        try await approve()
        monitor.beginBindingReview()
        let old = try await monitor.prepareBindings()
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.canEnable(old))
        let current = try await monitor.prepareBindings()
        XCTAssertTrue(monitor.canEnable(current))
        monitor.endBindingReview()
        monitor.recovery.checkIfReady(on: monitor)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(monitor.recovery.remembered)
        monitor.receive(.link(.waiting))
        connect(3)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testNoRememberWithoutLayerAndIdentityReview() async throws {
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review, remember: true)
        XCTAssertFalse(enabled)
        XCTAssertFalse(monitor.bindings.enabled)
        feed.identity = nil
        let unnamed = try await monitor.prepareBindings()
        XCTAssertFalse(unnamed.canRemember)
        let remembered = await monitor.enableBindings(unnamed, includeLayerSettings: true, remember: true)
        XCTAssertFalse(remembered)
        XCTAssertNil(approvals.current)
    }

    func testPermissionNeverFollowsADifferentPadOrAnEditedLayout() async throws {
        try await approve()
        let previous = feed.identity
        feed.identity = .init(product: 0x8297, serial: "other-pad")
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        feed.identity = previous
        layout = try Fixture.layout(shared: true)
        monitor.receive(.link(.waiting))
        connect(3)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testManualPauseForgetsAutomaticResumeAndReleasesTheHeldKey() async throws {
        try await approve()
        monitor.receive(.activity(1, Fixture.down, 80, .ready, true))
        await monitor.bindings.job?.value
        monitor.pauseBindings()
        XCTAssertEqual(shortcut.events, ["down", "up"])
        XCTAssertNil(approvals.current)
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
    }

    func testRetryAfterLaunchNeedsTheSameApprovalAndIdleState() async throws {
        try await approve()
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        shortcut.disabled = "App closed"
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.canRetryApprovedBindings)
        shortcut.disabled = nil
        monitor.receive(.activity(2, Fixture.down, 100, .ready, true))
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        monitor.retryApprovedBindings()
        monitor.receive(.activity(2, Fixture.up, 160, .ready, false))
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertTrue(monitor.canRetryApprovedBindings)
        monitor.beginBindingReview()
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        monitor.retryApprovedBindings()
        monitor.endBindingReview()
        XCTAssertFalse(monitor.bindings.enabled)
        monitor.retryApprovedBindings()
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        let job = try XCTUnwrap(monitor.recovery.job)
        await job.value
        XCTAssertNil(monitor.recovery.notice)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        monitor.pauseBindings()
        monitor.retryApprovedBindings()
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNil(approvals.current)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testRetryDoesNotArmAfterIdentityChangeOrApprovalRevocation() async throws {
        try await approve()
        shortcut.disabled = "App closed"
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        shortcut.disabled = nil
        let original = feed.identity
        feed.identity = .init(product: 0x8297, serial: "different")
        monitor.retryApprovedBindings()
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        feed.identity = original
        monitor.retryApprovedBindings()
        let pending = try XCTUnwrap(monitor.recovery.job)
        monitor.forgetAutomaticResume()
        await pending.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.canRetryApprovedBindings)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testMissingProviderOrLateRevocationCannotArmTheShortcut() async throws {
        try await approve()
        shortcut.disabled = "App closed"
        monitor.receive(.link(.waiting))
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertNotNil(monitor.recovery.notice)
        shortcut.disabled = nil
        feed.revoke = { [unowned self] in self.approvals.current = nil }
        monitor.receive(.link(.waiting))
        connect(3)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
    }

    func testHeldKeyOnReconnectNeverStartsAnAction() async throws {
        try await approve()
        monitor.receive(.link(.waiting))
        connect(2, held: true)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        monitor.receive(.activity(2, Fixture.up, 120, .ready, false))
        await monitor.recovery.job?.value
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertTrue(shortcut.events.isEmpty)
    }

    func testFileMutationAndFailedDeviceAdmissionPreventRestoring() async throws {
        try await approve()
        monitor.receive(.link(.waiting))
        feed.valid = false
        connect(2)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        feed.valid = true
        var changed = try store.load().preferences
        changed.layerFocusDelay = .relaxed
        _ = try store.save(changed, replacing: store.load())
        monitor.receive(.link(.waiting))
        connect(3)
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
    }

    func testEnterSettingsOrStopWhileRestoringNeverEnablesInBackground() async throws {
        try await approve()
        monitor.receive(.link(.waiting))
        connect(2)
        let pending = try XCTUnwrap(monitor.recovery.job)
        monitor.openSettings()
        await pending.value
        XCTAssertTrue(monitor.editing)
        XCTAssertFalse(monitor.bindings.enabled)
        monitor.setEditing(false)
        monitor.stop()
        await monitor.recovery.job?.value
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
    }
}
