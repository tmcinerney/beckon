import AppKit
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PreviewMenuTests: XCTestCase {
    func testClosedWindowReportsLostTalkerAlongsideARecordingWarningUntilReviewed() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        fixture.voice.reminder = "Check Talker after release."
        let monitor = fixture.monitor
        var prefs = monitor.preferences
        let groups = try await fixture.choices()
        let voice = try XCTUnwrap(groups.flatMap(\.options).first { $0.trigger == .hold })
        XCTAssertTrue(prefs.bind(voice, to: DailySetupFixture.mic, in: fixture.layout))
        let saved = await monitor.savePreferences(prefs, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        let review = try await monitor.prepareBindings()
        let enabled = await monitor.enableBindings(review)
        XCTAssertTrue(enabled)
        let delegate = PreviewDelegate(monitor: monitor)
        let menu = delegate.serviceMenu
        func notices() -> [String] {
            delegate.menuNeedsUpdate(menu)
            return menu.items.filter { !$0.isHidden }.map(\.title)
        }
        func press(_ route: String, at time: Int) async {
            monitor.receive(.activity(1, .edge(route: route, down: true), time, .ready, true))
            await monitor.bindings.job?.value
            monitor.receive(.activity(1, .edge(route: route, down: false), time + 100, .ready, false))
            await monitor.bindings.job?.value
        }
        await press("SA_23", at: 100)
        fixture.voice.failAtPress = true
        await press("SA_24", at: 500)
        XCTAssertTrue(notices().contains("Open Talker and review the shortcut."))
        XCTAssertTrue(notices().contains("Check Talker after release."))
        await press("SA_17", at: 800)
        XCTAssertEqual(fixture.rex.focused, [fixture.rex.destinations[0]])
        XCTAssertTrue(notices().contains { $0.contains("Talker") && $0.contains("paused") })
        XCTAssertTrue(notices().contains("Check Talker after release."))
        monitor.pauseBindings()
        XCTAssertFalse(notices().contains { $0.contains("Talker") && $0.contains("paused") })
    }

    func testServiceMenuControlsTheSameListenerAfterWindowCloses() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let monitor = fixture.monitor
        let delegate = PreviewDelegate(monitor: monitor)
        let menu = delegate.serviceMenu
        let state = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(state.title, "Stopped")
        XCTAssertFalse(state.isEnabled)
        XCTAssertNil(state.action)
        let toggle = try XCTUnwrap(menu.item(withTitle: "Start listening"))
        XCTAssertTrue(toggle.target === delegate)
        let index = menu.index(of: toggle)
        XCTAssertNotEqual(index, -1)
        menu.performActionForItem(at: index)
        XCTAssertEqual(monitor.session.link, .waiting)
        XCTAssertEqual(toggle.title, "Stop listening")
        XCTAssertEqual(state.title, "Waiting for pad")
        fixture.connect(1)
        XCTAssertTrue(state.title.contains("Reading layout"))
        let window = OffscreenWindow(PreviewWindow(monitor: monitor))
        window.window.delegate = delegate
        try await window.settle()
        window.close()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        XCTAssertEqual(state.title, "Bluetooth connected · Layer 1")
        XCTAssertEqual(monitor.session.link, .connected)
        monitor.setBrowsing(true)
        XCTAssertTrue(state.title.contains("Browse"))
        monitor.receive(.preferencesChanged(try XCTUnwrap(monitor.settingsRevision)))
        XCTAssertTrue(state.title.contains("Check layout"))
        XCTAssertTrue(state.title.contains("Browse"))
        menu.performActionForItem(at: index)
        XCTAssertEqual(state.title, "Stopped")
        XCTAssertEqual(toggle.title, "Start listening")
        XCTAssertEqual(monitor.session.link, .stopped)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testRetryAndAppCommandsAreAvailableWithoutOpeningWindows() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        await fixture.monitor.loadPreferences()
        let delegate = PreviewDelegate(monitor: fixture.monitor)
        let menu = delegate.serviceMenu
        let state = try XCTUnwrap(menu.items.first)
        for link: PadLink in [.otherController, .needsAccess, .unavailable] {
            fixture.monitor.receive(.link(link))
            let retry = try XCTUnwrap(menu.item(withTitle: "Try again"))
            XCTAssertEqual(state.title, fixture.monitor.session.label)
            menu.performActionForItem(at: menu.index(of: retry))
            XCTAssertEqual(fixture.monitor.session.link, .waiting)
            XCTAssertEqual(retry.title, "Stop listening")
        }
        for name in ["Settings…", "Show Beckon…"] {
            let item = try XCTUnwrap(menu.item(withTitle: name))
            XCTAssertTrue(item.target === delegate)
            XCTAssertNotNil(item.action)
        }
        XCTAssertEqual(menu.item(withTitle: "Settings…")?.keyEquivalent, ",")
        XCTAssertEqual(menu.item(withTitle: "Quit Beckon")?.action, #selector(NSApplication.terminate(_:)))
    }
}
