import Foundation
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

final class RecordingPadFeed: PadFeed {
    var emit: (@Sendable (Message) -> Void)?
    private(set) var selections: [LayerSelection] = []
    private(set) var previews: [GlowSelection] = []

    var verifyAction: @MainActor (LiveActionCheck) async -> Bool = { _ in true }

    @MainActor
    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        guard await consent() else { return false }
        return await verifyAction(check)
    }

    func preview(_ request: GlowSelection) { previews.append(request) }

    func select(_ request: LayerSelection) {
        selections.append(request)
    }

    @MainActor
    func send(_ message: Message) async {
        emit?(message)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

final class FollowApplicationsTests: XCTestCase {
    private let editor = "example.test.editor"
    private let editorPath = "/Applications/Test Editor.app"
    private let other = "example.test.other"
    private var editorApp: FocusIdentity { .init(bundleID: editor, path: editorPath, pid: 101) }
    private let otherFirst = LayerPosition(profile: 1, layer: 1)
    private let otherSecond = LayerPosition(profile: 1, layer: 2)

    private func layout(renamed: Bool = false, ambiguous: Bool = false) throws -> InputLayout {
        let keys = [["SA_1", "SA_2"], Array(repeating: "KC_NONE", count: 4),
                    Array(repeating: "KC_NONE", count: 4), Array(repeating: "KC_NONE", count: 3)]
        let neutral: [String: Any] = ["name": renamed ? "Renamed" : "Neutral", "layout": ["keymap": keys]]
        func linked(_ id: Int) -> [String: Any] {
            ["name": "Target", "linkedAppId": id, "layout": ["keymap": keys]]
        }
        let map: [String: Any] = [
            "linkedApps": [
                ["id": 7, "name": "Alternate", "process": ambiguous ? editor : other, "path": ""],
                ["id": 0, "name": "Editor", "process": editor, "path": editorPath],
            ],
            "profiles": [
                ["id": 18, "layers": [neutral, linked(0)]],
                ["id": 25, "layers": [neutral, linked(7)]],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: map, options: .sortedKeys)
        return try InputLayout(keymap: data, actions: Fixture.actions)
    }

    @MainActor
    private func withStore(_ body: (PadPreferenceStore) async throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await body(PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json")))
    }

    @MainActor
    private func started(_ store: PadPreferenceStore, ownID: String? = nil) -> (PadMonitor, RecordingPadFeed) {
        let feed = RecordingPadFeed()
        let monitor = PadMonitor(store: store, ownBundleID: ownID) { emit in
            feed.emit = emit
            return feed
        }
        monitor.start()
        return (monitor, feed)
    }

    @MainActor
    private func connected(_ feed: RecordingPadFeed, to layout: InputLayout,
                           token: UInt64 = 1, position: LayerPosition = Fixture.first) async {
        await feed.send(.connected(token, .usb, .success(layout)))
        await feed.send(.activity(token, .layer(position), 10, .ready, false))
    }

    @MainActor
    func testFollowingCannotUseAPathlessLinkMissingFromReview() async throws {
        try await withStore { store in
            let layout = try self.layout(ambiguous: true)
            let (monitor, feed) = started(store)
            defer { monitor.stop() }
            await connected(feed, to: layout, position: otherFirst)
            await optIn(monitor, layout: layout)
            XCTAssertTrue(monitor.following)
            let app = FocusIdentity(bundleID: editor, path: "/Other/Editor.app", pid: 109)
            XCTAssertEqual(layout.linkedLayer(forBundleID: editor, path: app.path, profile: 1), otherSecond)
            XCTAssertNil(layout.linkedApplication(at: otherSecond))
            let following = monitor.focused(app)
            await following?.value
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    @MainActor
    func testFollowingAnAppWaitsForTriggeredRexVerification() async throws {
        try await withStore { store in
            let layout = try self.layout()
            var prefs = PadPreferences()
            prefs.setFollowing(true, layout: layout)
            XCTAssertTrue(prefs.bind(PinnedFixture.one.reference, to: PinnedFixture.first, in: layout))
            _ = try store.save(prefs, replacing: store.load())
            let feed = RecordingPadFeed()
            let rex = RecordingRexClient()
            let monitor = PadMonitor(store: store, providers: [RexActions(rex)]) { emit in
                feed.emit = emit
                return feed
            }
            defer { monitor.stop() }
            await monitor.loadPreferences()
            monitor.start()
            await connected(feed, to: layout)
            let approval = try await monitor.prepareBindings()
            let enabled = await monitor.enableBindings(approval, includeLayerSettings: true)
            XCTAssertTrue(enabled)
            var following: Task<Void, Never>?
            rex.duringFocus = {
                following = monitor.focused(self.editorApp)
                try? await Task.sleep(for: .milliseconds(60))
                XCTAssertFalse(Task.isCancelled)
                XCTAssertTrue(feed.selections.isEmpty)
                if Task.isCancelled { rex.failure = .unverified }
                rex.duringFocus = nil
            }
            monitor.receive(.activity(1, Fixture.down, 10, .ready, true))
            monitor.receive(.activity(1, Fixture.up, 50, .ready, false))
            await monitor.bindings.job?.value
            await following?.value
            XCTAssertTrue(monitor.bindings.enabled)
            XCTAssertEqual(rex.requests, [PinnedFixture.one])
            XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
        }
    }

    @MainActor
    private func optIn(_ monitor: PadMonitor, layout: InputLayout) async {
        await monitor.loadPreferences()
        var draft = monitor.preferences
        draft.setFollowing(true, layout: layout)
        let saved = await monitor.savePreferences(draft, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        XCTAssertTrue(monitor.preferences.followApplications)
        if let review = monitor.mappingReview { XCTAssertTrue(monitor.confirmMapping(review)) }
    }

    @MainActor
    func testBeckonNeverFollowsItsOwnActivationOrConfirmsABrowsedProfile() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store, ownID: editor)
            defer { monitor.stop() }
            await connected(feed, to: map)
            await optIn(monitor, layout: map)
            XCTAssertTrue(monitor.following)
            await monitor.focused(editorApp)?.value
            XCTAssertTrue(feed.selections.isEmpty)
            monitor.browse(LayerPosition(profile: 1, layer: 1))
            XCTAssertNil(monitor.mappingReview)
            monitor.setBrowsing(false)
            XCTAssertNotNil(monitor.mappingReview)
        }
    }

    @MainActor
    func testOptInPersistsAndReloadOnlyFollowsFutureActivations() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await connected(feed, to: map)
            await monitor.loadPreferences()
            XCTAssertTrue(monitor.settingsLoaded)
            XCTAssertFalse(monitor.settingsExist)
            XCTAssertFalse(monitor.following)
            await monitor.focused(editorApp)?.value
            XCTAssertTrue(feed.selections.isEmpty)

            monitor.selectLayer(Fixture.second)
            let manual = try XCTUnwrap(feed.selections.last)
            XCTAssertNil(manual.intent.permission)
            XCTAssertTrue(manual.intent.valid(foreground: nil))
            XCTAssertEqual(monitor.session.active, Fixture.first)

            await optIn(monitor, layout: map)
            XCTAssertFalse(manual.intent.valid(foreground: nil))
            XCTAssertEqual(feed.selections.count, 1)
            XCTAssertEqual(try store.load().preferences, monitor.preferences)
            XCTAssertEqual(try store.load().preferences.layoutRevision, map.revision)
            monitor.stop()

            let (reopened, newFeed) = started(store)
            await reopened.loadPreferences()
            XCTAssertTrue(reopened.settingsExist)
            XCTAssertTrue(reopened.preferences.followApplications)
            XCTAssertFalse(reopened.following)
            await reopened.focused(editorApp)?.value
            await connected(newFeed, to: map)
            XCTAssertFalse(reopened.following)
            XCTAssertTrue(reopened.confirmMapping(try XCTUnwrap(reopened.mappingReview)))
            XCTAssertTrue(reopened.following)
            XCTAssertTrue(newFeed.selections.isEmpty)
            await reopened.focused(editorApp)?.value
            let automatic = try XCTUnwrap(newFeed.selections.last)
            XCTAssertEqual(automatic.intent.permission?.app.bundleID, editor)
            XCTAssertEqual(automatic.intent.permission?.app.path, editorPath)
            XCTAssertEqual(automatic.position, Fixture.second)
            XCTAssertEqual(automatic.from, Fixture.first)
            XCTAssertEqual(automatic.connection, 1)
            XCTAssertEqual(reopened.session.active, Fixture.first)

            await newFeed.send(.activity(1, nil, 20, .changing(Fixture.second), false))
            await newFeed.send(.activity(1, .layer(Fixture.second), 30, .ready, false))
            XCTAssertEqual(reopened.session.active, Fixture.second)
            await reopened.focused(editorApp)?.value
            XCTAssertEqual(newFeed.selections.count, 1)
            var disabled = reopened.preferences
            disabled.setFollowing(false, layout: map)
            let savedDisabled = await reopened.savePreferences(disabled, revision: reopened.settingsRevision)
            XCTAssertTrue(savedDisabled)
            XCTAssertFalse(try store.load().preferences.followApplications)
            XCTAssertFalse(reopened.following)
        }
    }

    @MainActor
    func testFocusUsesActiveProfileAndMatchingIdentity() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await connected(feed, to: map, position: otherFirst)
            await optIn(monitor, layout: map)

            await monitor.focused(editorApp)?.value
            await monitor.focused(.init(bundleID: "example.test.unknown", path: nil, pid: 101))?.value
            monitor.selectLayer(Fixture.second)
            XCTAssertTrue(feed.selections.isEmpty)

            await monitor.focused(.init(bundleID: other, path: "/Alternate/Test App.app", pid: 101))?.value
            let alternate = try XCTUnwrap(feed.selections.last)
            XCTAssertEqual(alternate.position, otherSecond)
            XCTAssertEqual(alternate.from, otherFirst)

            await feed.send(.activity(1, .layer(Fixture.first), 20, .ready, false))
            XCTAssertFalse(alternate.intent.valid(foreground: .init(bundleID: other, path: alternate.intent.permission?.app.path, pid: 101)))
            XCTAssertFalse(monitor.mappingConfirmed)
            XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
            await monitor.focused(.init(bundleID: editor, path: "/Wrong/Test Editor.app", pid: 101))?.value
            await monitor.focused(.init(bundleID: editor, path: nil, pid: 101))?.value
            XCTAssertEqual(feed.selections.count, 1)
            await monitor.focused(editorApp)?.value
            XCTAssertEqual(feed.selections.last?.position, Fixture.second)
            XCTAssertEqual(feed.selections.count, 2)
        }
    }

    @MainActor
    func testReconnectionWithDifferentLayoutRequiresReviewForFollowing() async throws {
        try await withStore { store in
            let original = try layout()
            let changed = try layout(renamed: true)
            let (monitor, feed) = started(store)
            await connected(feed, to: original)
            await optIn(monitor, layout: original)
            await monitor.focused(editorApp)?.value
            let previous = try XCTUnwrap(feed.selections.last)

            await connected(feed, to: changed, token: 2)
            await feed.send(.activity(1, .layer(Fixture.second), 20, .ready, false))
            XCTAssertFalse(previous.intent.valid(foreground: editorApp))
            XCTAssertEqual(monitor.session.active, Fixture.first)
            XCTAssertTrue(monitor.needsReview)
            XCTAssertFalse(monitor.following)
            await monitor.focused(editorApp)?.value
            XCTAssertEqual(feed.selections.count, 1)
            let staleSave = await monitor.savePreferences(monitor.preferences, revision: monitor.settingsRevision)
            XCTAssertFalse(staleSave)
            XCTAssertEqual(try store.load().preferences.layoutRevision, original.revision)

            monitor.selectLayer(Fixture.second)
            XCTAssertEqual(feed.selections.count, 2)
            XCTAssertNil(feed.selections.last?.intent.permission)
            XCTAssertEqual(feed.selections.last?.connection, 2)
        }
    }

    @MainActor
    func testInactiveHeldAndBlockedControlsSuppressAutomaticRequests() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await feed.send(.connected(1, .usb, .success(map)))
            await optIn(monitor, layout: map)
            XCTAssertFalse(monitor.following)
            await monitor.focused(editorApp)?.value
            XCTAssertTrue(feed.selections.isEmpty)

            await feed.send(.activity(1, .layer(Fixture.first), 10, .ready, false))
            XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
            await monitor.focused(editorApp)?.value
            let queued = try XCTUnwrap(feed.selections.last?.intent)
            XCTAssertTrue(queued.valid(foreground: editorApp))
            await feed.send(.activity(1, Fixture.down, 11, .ready, true))
            XCTAssertFalse(queued.valid(foreground: editorApp))
            await monitor.focused(editorApp)?.value
            monitor.selectLayer(Fixture.second)
            await feed.send(.activity(1, Fixture.up, 12, .ready, false))
            XCTAssertEqual(feed.selections.count, 1)

            for control in [LayerControl.reading, .changing(Fixture.second),
                            .unconfirmed, .layoutChanged, .different, .rejected] {
                await feed.send(.activity(1, .layer(Fixture.first), 20, control, false))
                XCTAssertFalse(monitor.following, "Unexpected following in \(control)")
                await monitor.focused(editorApp)?.value
            }
            XCTAssertEqual(feed.selections.count, 1)
            monitor.selectLayer(Fixture.second)
            let manual = try XCTUnwrap(feed.selections.last)
            XCTAssertNil(manual.intent.permission)
            await feed.send(.activity(1, nil, 30, .unconfirmed, false))
            XCTAssertFalse(manual.intent.valid(foreground: nil))
            monitor.selectLayer(Fixture.second)
            XCTAssertEqual(feed.selections.count, 2)
        }
    }

    @MainActor
    func testSavingAStaleDraftCancelsQueuedFocus() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await connected(feed, to: map)
            await optIn(monitor, layout: map)
            await monitor.focused(editorApp)?.value
            let queued = try XCTUnwrap(feed.selections.last?.intent)
            XCTAssertTrue(queued.valid(foreground: editorApp))

            var staleDraft = monitor.preferences
            staleDraft.layoutRevision = "stale synthetic layout"
            let saved = await monitor.savePreferences(staleDraft, revision: monitor.settingsRevision)
            XCTAssertFalse(saved)
            XCTAssertNotNil(monitor.settingsError)
            XCTAssertFalse(monitor.following)
            XCTAssertFalse(queued.valid(foreground: editorApp))
            XCTAssertEqual(try store.load().preferences.layoutRevision, map.revision)
            await monitor.loadPreferences()
            XCTAssertTrue(monitor.following)
            XCTAssertEqual(feed.selections.count, 1)
        }
    }

    @MainActor
    func testBrowseEditAndRehearsalPauseFollowingAndInvalidateQueuedSelections() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await connected(feed, to: map)
            await optIn(monitor, layout: map)
            let key = PhysicalKey(position: Fixture.first, number: 1)
            XCTAssertTrue(monitor.canTest(key))
            let modes: [(start: () -> Void, stop: () -> Void)] = [
                ({ monitor.setBrowsing(true) }, { monitor.setBrowsing(false) }),
                ({ monitor.setEditing(true) }, { monitor.setEditing(false) }),
                ({ monitor.test(key) }, { monitor.stopTesting() }),
            ]
            for (index, mode) in modes.enumerated() {
                await monitor.focused(editorApp)?.value
                let queued = try XCTUnwrap(feed.selections.last)
                XCTAssertTrue(queued.intent.valid(foreground: editorApp))
                mode.start()
                XCTAssertFalse(monitor.following)
                XCTAssertFalse(queued.intent.valid(foreground: editorApp))
                await monitor.focused(editorApp)?.value
                monitor.selectLayer(Fixture.second)
                mode.stop()
                XCTAssertTrue(monitor.following)
                XCTAssertEqual(feed.selections.count, index + 1)
            }
        }
    }

    @MainActor
    func testSupersedingFocusAndStopCancelQueuedIntents() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            await connected(feed, to: map)
            await optIn(monitor, layout: map)
            await monitor.focused(editorApp)?.value
            let focus = try XCTUnwrap(feed.selections.last?.intent)
            XCTAssertTrue(focus.valid(foreground: editorApp))
            XCTAssertFalse(focus.valid(foreground: .init(bundleID: editor, path: editorPath, pid: 102)))
            XCTAssertFalse(focus.valid(foreground: .init(bundleID: other, path: editorPath, pid: 101)))
            XCTAssertFalse(focus.valid(foreground: .init(bundleID: editor, path: nil, pid: 101)))
            XCTAssertFalse(focus.valid(foreground: .init(bundleID: editor, path: "/Different/Test Editor.app", pid: 101)))
            await monitor.focused(.init(bundleID: "example.test.unlinked", path: nil, pid: 101))?.value
            XCTAssertFalse(focus.valid(foreground: editorApp))
            XCTAssertEqual(feed.selections.count, 1)

            monitor.selectLayer(Fixture.second)
            let manual = try XCTUnwrap(feed.selections.last?.intent)
            await monitor.focused(.init(bundleID: "example.test.unlinked", path: nil, pid: 101))?.value
            XCTAssertTrue(manual.valid(foreground: .init(bundleID: other, path: nil, pid: 101)))
            await monitor.focused(editorApp)?.value
            let replacement = try XCTUnwrap(feed.selections.last?.intent)
            XCTAssertFalse(manual.valid(foreground: .init(bundleID: other, path: nil, pid: 101)))
            XCTAssertTrue(replacement.valid(foreground: editorApp))
            monitor.stop()
            XCTAssertFalse(replacement.valid(foreground: editorApp))
            await feed.send(.activity(1, .layer(Fixture.first), 40, .ready, false))
            await monitor.focused(editorApp)?.value
            XCTAssertEqual(monitor.session.link, .stopped)
            XCTAssertEqual(feed.selections.count, 3)
        }
    }

    @MainActor
    func testExternalOptOutPreventsTheNextActivationEvenBeforeReload() async throws {
        try await withStore { store in
            let map = try layout()
            let (monitor, feed) = started(store)
            defer { monitor.stop() }
            await connected(feed, to: map)
            await optIn(monitor, layout: map)
            XCTAssertTrue(monitor.following)
            _ = try store.save(PadPreferences(), replacing: store.load())
            await monitor.focused(editorApp)?.value
            XCTAssertTrue(feed.selections.isEmpty)
            XCTAssertFalse(monitor.following)
            XCTAssertNotNil(monitor.settingsError)
        }
    }

    func testSocketCandidatesUseOnlyAbsoluteRuntimeAndStatePaths() {
        let home = "/Users/Test Fixture"
        let fallback = home + "/.local/state/beckon/beckon.sock"
        XCTAssertEqual(ControllerPresence.socketPaths(environment: [:], home: home), [fallback])
        XCTAssertEqual(ControllerPresence.socketPaths(environment: [
            "XDG_RUNTIME_DIR": "/synthetic/run", "XDG_STATE_HOME": "/synthetic/state",
        ], home: home), [fallback, "/synthetic/run/beckon.sock", "/synthetic/state/beckon/beckon.sock"])
        XCTAssertEqual(ControllerPresence.socketPaths(environment: [
            "XDG_RUNTIME_DIR": "relative", "XDG_STATE_HOME": "",
        ], home: home), [fallback])
        XCTAssertEqual(ControllerPresence.socketPaths(environment: [
            "XDG_STATE_HOME": home + "/.local/state",
        ], home: home), [fallback])
    }
}
