import Combine
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class ConfigurationRevisionTests: XCTestCase {
    @MainActor
    func testRestartKeepsTheRevisionOfAnUnchangedDraftAndResumesCounting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        _ = try store.save(.initial, replacing: store.load())
        let monitor = PadMonitor(store: store) { _ in SettingsWatchFeed() }
        defer { monitor.stop() }
        await monitor.loadPreferences()
        let revision = try XCTUnwrap(monitor.settingsRevision)
        monitor.openSettings()
        monitor.startListening()
        XCTAssertEqual(monitor.settingsSaveDecision(monitor.preferences, revision: revision).outcome, .blocked(.busy))
        XCTAssertTrue(monitor.session.capAttributionSuspended)
        monitor.receive(.connected(1, .usb, .success(try Fixture.layout())))
        monitor.receive(.activity(1, .layer(Fixture.first), 1, .ready, false))
        try await waitForSettings { !monitor.settingsBusy }
        XCTAssertEqual(monitor.settingsRevision, revision)
        XCTAssertTrue(monitor.editing)
        monitor.setEditing(false)
        XCTAssertTrue(monitor.session.canSelectLayer)
        monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
        monitor.receive(.activity(1, Fixture.up, 20, .ready, false))
        XCTAssertEqual(monitor.session.completed, 1)
    }

    @MainActor
    func testExplicitLayoutReloadReadsNewPreferencesAndHoldsBackEarlyEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let monitor = PadMonitor(store: store) { _ in SettingsWatchFeed() }
        let saved = try store.save(.initial, replacing: store.load())
        monitor.startListening()
        defer { monitor.stop() }
        let map = try Fixture.layout()
        monitor.receive(.connected(1, .usb, .success(map)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
        monitor.receive(.activity(1, Fixture.up, 20, .ready, false))
        XCTAssertEqual(monitor.session.completed, 0, "Launch defaults cannot attribute contacts before the first read")
        monitor.openSettings()
        try await waitForSettings { monitor.editing && !monitor.settingsBusy }
        XCTAssertTrue(monitor.editing)
        XCTAssertEqual(monitor.preferences, .initial)
        monitor.setEditing(false)
        let revision = try XCTUnwrap(monitor.settingsRevision)
        _ = try store.save(PadPreferences(), replacing: saved)
        monitor.receive(.preferencesChanged(revision))
        XCTAssertNil(monitor.settingsRevision)
        monitor.reloadLayout()
        XCTAssertTrue(monitor.settingsBusy)
        try await waitForSettings { !monitor.settingsBusy }
        XCTAssertEqual(monitor.preferences.caps, [])
        XCTAssertFalse(monitor.session.capAttributionSuspended)
        XCTAssertNil(monitor.settingsError)
        XCTAssertNotNil(monitor.settingsRevision)
    }

    @MainActor
    func testExternalAtomicCapChangeInvalidatesAttributionWithFollowingOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let pair = try XCTUnwrap(KeyPair(1, 2))
        var wide = PadPreferences()
        wide.setWide(pair, enabled: true)
        _ = try store.save(wide, replacing: store.load())

        let feed = SettingsWatchFeed()
        let monitor = PadMonitor(store: store, settingsWatchInterval: .milliseconds(10)) { _ in feed }
        monitor.start()
        defer { monitor.stop() }
        await monitor.loadPreferences()
        let revision = try XCTUnwrap(monitor.settingsRevision)
        monitor.receive(.connected(1, .usb, .success(try Fixture.layout())))
        monitor.receive(.activity(1, .layer(Fixture.first), 1, .ready, false))
        let first = PhysicalKey(position: Fixture.first, number: 1)
        let second = PhysicalKey(position: Fixture.first, number: 2)
        let review = try XCTUnwrap(monitor.mappingReview)
        XCTAssertTrue(monitor.confirmMapping(review))
        XCTAssertFalse(monitor.following)
        XCTAssertEqual(monitor.session.canonical(second), first)
        monitor.test(second)
        monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 2, .ready, true))
        XCTAssertTrue(monitor.session.isDown(first))

        let split = Data(#"{"version":1,"wideCaps":[],"followApplications":false}"#.utf8)
        try split.write(to: store.url, options: .atomic)
        try await waitForSettings { monitor.settingsError != nil }
        XCTAssertNotNil(monitor.settingsError)
        XCTAssertNil(monitor.settingsRevision)
        XCTAssertEqual(monitor.settingsSaveDecision(.initial, revision: revision).outcome, .blocked(.staleRevision))
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.confirmMapping(review))
        XCTAssertNil(monitor.testKey)
        XCTAssertFalse(monitor.session.isDown(first))

        monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 5, .ready, false))
        monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 6, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 7, .ready, false))
        XCTAssertTrue(monitor.session.counts.isEmpty)
        XCTAssertFalse(monitor.canTest(second))
        monitor.selectLayer(Fixture.second)
        XCTAssertTrue(feed.selections.isEmpty)

        await monitor.loadPreferences()
        XCTAssertNil(monitor.settingsError)
        XCTAssertNotEqual(monitor.settingsRevision, revision)
        monitor.receive(.preferencesChanged(revision))
        XCTAssertNil(monitor.settingsError, "A late alert cannot revoke the replacement revision")
        XCTAssertEqual(monitor.preferences.caps, [])
        XCTAssertEqual(monitor.session.canonical(second), second)
        monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 8, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_2", down: false), 9, .ready, false))
        XCTAssertEqual(monitor.session.counts, [second: 1])
        XCTAssertFalse(monitor.confirmMapping(review))
        XCTAssertEqual(try Data(contentsOf: store.url), split)
    }

    @MainActor
    func testStopPausesChecksAndRestartDoesNotLoadAnExternalOptIn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let initial = try store.save(PadPreferences(), replacing: store.load())
        let layout = try Fixture.layout()
        let feed = SettingsWatchFeed()
        let monitor = PadMonitor(store: store, settingsWatchInterval: .milliseconds(10)) { _ in feed }
        monitor.start()
        defer { monitor.stop() }
        await monitor.loadPreferences()
        let revision = try XCTUnwrap(monitor.settingsRevision)

        monitor.stop()
        var external = PadPreferences()
        external.setFollowing(true, layout: layout)
        _ = try store.save(external, replacing: initial)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(monitor.settingsRevision, revision)
        XCTAssertNil(monitor.settingsError)

        monitor.startListening()
        monitor.receive(.connected(2, .usb, .success(layout)))
        monitor.receive(.activity(2, .layer(Fixture.first), 1, .ready, false))
        monitor.receive(.activity(2, Fixture.down, 10, .ready, true))
        monitor.receive(.activity(2, Fixture.up, 40, .ready, false))
        XCTAssertEqual(monitor.session.completed, 0, "A restart must validate the previous snapshot before counting")
        XCTAssertFalse(monitor.session.canSelectLayer)
        try await waitForSettings { monitor.settingsError != nil }
        XCTAssertTrue(monitor.session.capAttributionSuspended)
        XCTAssertFalse(monitor.preferences.followApplications)
        XCTAssertNil(monitor.mappingReview)

        monitor.openSettings()
        XCTAssertTrue(monitor.editing)
        XCTAssertNil(monitor.settingsRevision, "The editor requires an explicit reload")
        let stale = await monitor.savePreferences(.initial, revision: revision)
        XCTAssertFalse(stale)
        await monitor.loadPreferences()
        XCTAssertEqual(monitor.preferences, external)
        XCTAssertNotEqual(monitor.settingsRevision, revision)
        XCTAssertTrue(monitor.editing)
        monitor.setEditing(false)
        XCTAssertFalse(monitor.following, "External opt-in still requires the user to confirm this pad")
    }

    @MainActor
    func testOpeningSettingsWhilePausedWaitsForTheActualSavedLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let saved = try store.save(PadPreferences(), replacing: store.load())
        let monitor = PadMonitor(store: store) { _ in fatalError("Opening paused settings cannot start a pad") }

        monitor.openSettings()
        XCTAssertFalse(monitor.editing)
        XCTAssertNil(monitor.settingsRevision)
        try await waitForSettings { monitor.editing }
        XCTAssertEqual(monitor.session.link, .stopped)
        XCTAssertTrue(monitor.editing)
        XCTAssertNotNil(monitor.settingsRevision)
        XCTAssertEqual(monitor.preferences, saved.preferences)
        XCTAssertEqual(try store.load(), saved)
    }

    @MainActor
    func testDraftBelongsToTheReadThatCreatedIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let monitor = PadMonitor(store: store) { _ in fatalError("editor does not need a pad") }
        let defaults = monitor.preferences
        let beforeLoading = monitor.settingsRevision
        _ = try store.save(PadPreferences(), replacing: store.load())
        await monitor.loadPreferences()
        let early = await monitor.savePreferences(defaults, revision: beforeLoading)
        XCTAssertFalse(early)
        let loaded = try XCTUnwrap(monitor.settingsRevision)
        XCTAssertEqual(monitor.settingsSaveDecision(monitor.preferences, revision: loaded).outcome, .blocked(.unchanged))
        let unchanged = await monitor.savePreferences(monitor.preferences, revision: loaded)
        XCTAssertFalse(unchanged)
        await monitor.loadPreferences()
        XCTAssertEqual(monitor.settingsSaveDecision(defaults, revision: loaded).outcome, .blocked(.staleRevision))
        let stale = await monitor.savePreferences(defaults, revision: loaded)
        XCTAssertFalse(stale)
        XCTAssertEqual(try store.load().preferences, PadPreferences())
        let edited = await monitor.savePreferences(defaults, revision: monitor.settingsRevision)
        XCTAssertTrue(edited)
        XCTAssertEqual(try store.load().preferences, defaults)
    }

    @MainActor
    func testUntouchedDefaultsDoNotCreateAFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let monitor = PadMonitor(store: store) { _ in fatalError("editor does not need a pad") }
        var loaded: [PadPreferences] = []
        let updates = monitor.$preferences.dropFirst().sink { loaded.append($0) }
        defer { updates.cancel() }
        await monitor.loadPreferences()
        XCTAssertEqual(loaded, [.initial])
        XCTAssertTrue(monitor.settingsLoaded)
        XCTAssertFalse(monitor.settingsExist)
        let accepted = await monitor.savePreferences(monitor.preferences, revision: monitor.settingsRevision)
        XCTAssertFalse(accepted)
        XCTAssertFalse(try store.load().exists)
    }

    @MainActor
    private func waitForSettings(_ finished: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !finished(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class SettingsWatchFeed: PadFeed {
    var selections: [LayerSelection] = []
    func select(_ request: LayerSelection) { selections.append(request) }
}
