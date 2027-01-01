import AppKit
import ServiceManagement
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PreviewLifecycleTests: XCTestCase {
    func testLaunchPreferencesDefaultOnAndCanBeChangedIndependently() {
        var stored: [PreviewLaunchPreferences.Option: Bool] = [:]
        let options = PreviewLaunchPreferences(read: { stored[$0] }, write: { stored[$0] = $1 })
        XCTAssertTrue(options.shouldListen(arguments: []))
        XCTAssertTrue(options.shouldShowWindow(arguments: []))
        XCTAssertFalse(options.shouldListen(arguments: ["--paused"]))
        XCTAssertFalse(options.shouldShowWindow(arguments: ["--hidden"]))
        XCTAssertTrue(stored.isEmpty)
        options.toggle(.startListening)
        XCTAssertFalse(options.shouldListen(arguments: []))
        XCTAssertTrue(options.shouldShowWindow(arguments: []))
        options.toggle(.showWindow)
        XCTAssertFalse(options.shouldShowWindow(arguments: []))
        XCTAssertEqual(stored, [.startListening: false, .showWindow: false])
    }

    func testSleepAndSessionSwitchResumeOnceAfterBothClear() {
        let center = NotificationCenter()
        var listening = false
        var starts = 0
        var stops = 0
        let life = PreviewListeningLifecycle(isListening: { listening }, start: {
            starts += 1
            listening = true
        }, stop: {
            stops += 1
            listening = false
        }, changed: {})
        life.observe(center)
        life.observe(center)
        life.launch(startAutomatically: true)
        life.launch(startAutomatically: true)
        XCTAssertEqual(starts, 1)

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(life.willResume)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(life.suspended)
        XCTAssertEqual(starts, 1)
        center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertFalse(life.willResume)
        XCTAssertTrue(listening)
        XCTAssertEqual(starts, 2)
    }

    func testWorkspaceNeverRestartsAPausedFailedOrUnstartedListener() {
        for link in [PadLink.stopped, .needsAccess, .otherController, .unavailable] {
            let center = NotificationCenter()
            var starts = 0
            let life = PreviewListeningLifecycle(isListening: { link.running },
                                                 start: { starts += 1 }, stop: { XCTFail("Listener was stopped") },
                                                 changed: {})
            life.observe(center)
            center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            life.launch(startAutomatically: true)
            center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertEqual(starts, 0, "\(link)")
        }
    }

    func testStopWhileSleepingAndQuitBothDiscardThePendingResume() {
        for quit in [false, true] {
            let center = NotificationCenter()
            var listening = true
            var starts = 0
            let life = PreviewListeningLifecycle(isListening: { listening }, start: { starts += 1 },
                                                 stop: { listening = false }, changed: {})
            life.observe(center)
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            XCTAssertTrue(life.willResume)
            if quit { life.end() }
            else { life.toggle() }
            XCTAssertFalse(life.willResume)
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertEqual(starts, 0)
        }
    }

    func testResumeWaitsForPadMonitorDrainAndASecondSleepCancelsTheQueuedStart() throws {
        let center = NotificationCenter()
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        var feeds = [DrainingPreviewFeed]()
        let monitor = PadMonitor(store: fixture.store) { _ in
            let feed = DrainingPreviewFeed()
            feeds.append(feed)
            return feed
        }
        defer { monitor.stop(); feeds.forEach { $0.finishDrain() } }
        let life = PreviewListeningLifecycle(isListening: { monitor.session.link.running },
                                             start: { monitor.startListening() }, stop: { monitor.stop() },
                                             changed: {})
        life.observe(center)
        life.launch(startAutomatically: true)
        XCTAssertEqual(feeds.count, 1)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(monitor.session.link, .stopped)
        XCTAssertEqual(feeds.first?.didStop, true)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(feeds.count, 1, "Wait until the old listener has drained.")
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(feeds.count, 1)
        feeds.first?.finishDrain()
        XCTAssertEqual(feeds.count, 2, "Only the latest permitted start survives the drain.")
    }

    func testLoginMenuReflectsApprovalAndChangesRegistrationOnlyOnExplicitActions() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var status = SMAppService.Status.notRegistered
        var writes = [String]()
        let registration = PreviewLoginItem(eligibilityProblem: { nil }, status: { status }, register: {
            writes.append("register")
            status = .requiresApproval
        }, unregister: {
            writes.append("unregister")
            status = .notRegistered
        }, openSettings: { writes.append("settings") })
        let prefs = PreviewLaunchPreferences(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected preference write") })
        let delegate = PreviewDelegate(monitor: fixture.monitor, launchPreferences: prefs, loginItem: registration)
        let menu = delegate.serviceMenu
        let toggle = try XCTUnwrap(menu.item(withTitle: "Open at Login"))
        let settings = try XCTUnwrap(menu.item(withTitle: "Open Login Items Settings…"))
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertTrue(settings.isHidden)

        menu.performActionForItem(at: menu.index(of: toggle))
        XCTAssertEqual(writes, ["register"])
        XCTAssertEqual(toggle.state, .mixed)
        XCTAssertFalse(settings.isHidden)
        XCTAssertNotNil(menu.item(withTitle: "Approve Beckon in Login Items in System Settings."))

        menu.performActionForItem(at: menu.index(of: settings))
        XCTAssertEqual(writes, ["register", "settings"])

        status = .enabled
        delegate.menuNeedsUpdate(menu)
        XCTAssertEqual(toggle.state, .on)
        XCTAssertTrue(settings.isHidden)
        menu.performActionForItem(at: menu.index(of: toggle))
        XCTAssertEqual(writes, ["register", "settings", "unregister"])
        XCTAssertEqual(toggle.state, .off)
    }

    func testUnavailableLoginItemAndRegistrationFailureHaveDistinctGuidance() {
        var unavailable = PreviewLoginItem(eligibilityProblem: { "Use a signed local copy." },
                                           status: { XCTFail("Checked invalid bundle"); return .notRegistered },
                                           register: { XCTFail("Registered invalid bundle") },
                                           unregister: { XCTFail("Unregistered invalid bundle") },
                                           openSettings: { XCTFail("Opened settings") })
        XCTAssertFalse(unavailable.state.canChange)
        unavailable.toggle()
        XCTAssertEqual(unavailable.guidance, "Use a signed local copy.")

        var failed = PreviewLoginItem(eligibilityProblem: { nil }, status: { .notRegistered },
                                      register: { throw CocoaError(.fileWriteNoPermission) },
                                      unregister: { XCTFail("Unregistered unregistered app") },
                                      openSettings: { XCTFail("Opened settings during registration") })
        failed.toggle()
        XCTAssertFalse(failed.state.wantsRegistration)
        XCTAssertTrue(failed.showsSettings)
        XCTAssertEqual(failed.guidance, "Couldn’t turn on Open at Login. Check Login Items in System Settings and try again.")
    }
}

@MainActor
private final class DrainingPreviewFeed: PadFeed {
    private var onDrain: (@MainActor @Sendable () -> Void)?
    private(set) var didStop = false

    func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void) {
        didStop = true
        onDrain = done
    }

    func finishDrain() {
        let done = onDrain
        onDrain = nil
        done?()
    }

    nonisolated func select(_ request: LayerSelection) {}
}
