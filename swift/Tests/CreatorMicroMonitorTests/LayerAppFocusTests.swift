import Foundation
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class LayerAppFocusTests: XCTestCase {
    private let beckon = FocusIdentity(bundleID: "example.preview", path: nil, pid: 5)
    private let editor = FocusIdentity(bundleID: "example.editor", path: "/Applications/Editor.app", pid: 10)
    private let third = LayerPosition(profile: 0, layer: 3)
    private var foreground: FocusIdentity?
    private var candidates = [FocusIdentity]()
    private var activated = [FocusIdentity]()
    private var accept = true
    private var settleDurations = [Duration]()
    private var holdsSettles = false
    private var pendingSettles = [CheckedContinuation<Void, Never>]()
    private var now = ContinuousClock.Instant.now

    private func run(follow: Bool = false, configure: Bool = true, own: String? = nil,
                     delay: LayerFocusDelay = .standard,
                     _ body: (PadMonitor, RecordingPadFeed) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("layout.json"))
        let map = try InputLayout(keymap: Data(#"""
        {"linkedApps":[{"id":1,"name":"Editor","path":"/Applications/Editor.app","process":"example.editor"},
                       {"id":2,"name":"Mail","process":"example.mail"}],
         "profiles":[{"name":"One","layers":[
           {"name":"Start","layout":{"keymap":[["SA_1","B"],["C","D","E","F"],["G","H","I","J"],["K","L","M"]]}},
           {"name":"Work","linkedAppId":1,"layout":{"keymap":[["SA_1","B"],["C","D","E","F"],["G","H","I","J"],["K","L","M"]]}},
           {"name":"Write","linkedAppId":2,"layout":{"keymap":[["SA_1","B"],["C","D","E","F"],["G","H","I","J"],["K","L","M"]]}}
         ]}]}
        """#.utf8), actions: Fixture.actions)
        var prefs = PadPreferences.initial
        prefs.setFocusing(true, layout: map)
        prefs.setFollowing(follow, layout: map)
        prefs.layerFocusDelay = delay
        XCTAssertTrue(prefs.hasLayerSettings)
        XCTAssertEqual(prefs.layoutRevision, map.revision)
        _ = try store.save(prefs, replacing: store.load())
        foreground = beckon
        candidates = [editor]
        let feed = RecordingPadFeed()
        let workspace = LayerAppWorkspace(
            frontmost: { self.foreground }, running: { _ in self.candidates },
            activate: { target in
                self.activated.append(target)
                if self.accept { self.foreground = target }
                return self.accept
            }, settle: { duration in
                try Task.checkCancellation()
                self.settleDurations.append(duration)
                if self.holdsSettles {
                    await withCheckedContinuation { self.pendingSettles.append($0) }
                }
            }, poll: {}, now: { self.now })
        let m = PadMonitor(store: store, ownBundleID: own ?? beckon.bundleID, appWorkspace: workspace) {
            feed.emit = $0
            return feed
        }
        defer { m.stop() }
        await m.loadPreferences()
        m.start()
        m.receive(.connected(1, .bluetooth, .success(map)))
        m.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        XCTAssertNil(m.appFocusJob)
        if configure { XCTAssertTrue(m.confirmMapping(try XCTUnwrap(m.mappingReview))) }
        try await body(m, feed)
    }

    func testFollowingAppChangesOnlyThePadAndSendsOneTransportSpecificPreview() async throws {
        try await run(follow: true) { m, feed in
            let layout = try XCTUnwrap(m.session.layout)
            var prefs = m.preferences
            prefs.setGlow(.dim, for: .bluetooth, layout: layout)
            let saved = await m.savePreferences(prefs, revision: m.settingsRevision)
            XCTAssertTrue(saved)
            XCTAssertTrue(feed.previews.isEmpty)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.last?.position, Fixture.second)
            m.receive(.activity(1, nil, 1, .changing(Fixture.second, origin: .application), false))
            XCTAssertNil(m.glowJob)
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .application))
            await m.glowJob?.value
            XCTAssertEqual(feed.previews.map(\.position), [Fixture.second])
            XCTAssertNil(m.appFocusJob)
            XCTAssertTrue(self.settleDurations.isEmpty)
            let first = try XCTUnwrap(feed.previews.first)
            XCTAssertEqual(first.snapshot.preferences.glow(for: .bluetooth), .dim)
            m.receive(.glow(0, Fixture.second, .rejected))
            m.receive(.glow(1, Fixture.first, .rejected))
            XCTAssertNil(m.glowStatus)
            m.receive(.glow(1, Fixture.second, .accepted))
            XCTAssertEqual(m.glowStatus, .accepted)
            m.receive(.activity(1, .layer(Fixture.second), 3, .ready, false, source: .sensor))
            XCTAssertEqual(feed.previews.count, 1)
            m.receive(.activity(1, .layer(Fixture.first), 4, .ready, false, source: .sensor))
            let queued = try XCTUnwrap(m.glowJob)
            XCTAssertNil(m.glowStatus)
            m.setBrowsing(true)
            await queued.value
            XCTAssertEqual(feed.previews.count, 1)
            XCTAssertFalse(first.intent.current)
            m.setBrowsing(false)
            m.receive(.connected(2, .usb, .success(layout)))
            m.receive(.activity(2, .layer(Fixture.first), 6, .ready, false))
            XCTAssertTrue(m.confirmMapping(try XCTUnwrap(m.mappingReview)))
            m.receive(.activity(2, .layer(Fixture.second), 7, .ready, false, source: .sensor))
            await m.glowJob?.value
            XCTAssertEqual(feed.previews.count, 1)
        }
    }

    func testBatteryReadingStaysOnItsOwnConnection() async throws {
        try await run { m, _ in
            m.receive(.power(8, .init(percent: 12, charging: true)))
            XCTAssertNil(m.session.power)
            m.receive(.power(1, .init(percent: 82, charging: true)))
            XCTAssertEqual(m.session.power?.percent, 82)
            XCTAssertEqual(m.session.power?.charging, true)
            XCTAssertEqual(m.session.transport, .bluetooth)
            m.receive(.link(.waiting))
            XCTAssertNil(m.session.power)
        }
    }

    func testActivationChecksActualForegroundAndDoesNotRelaunchASubstitute() async throws {
        let link = LinkedApplication(name: "Editor", bundleID: editor.bundleID, path: editor.path)
        foreground = beckon
        var polls = 0
        var workspace = LayerAppWorkspace(
            frontmost: { self.foreground }, running: { _ in [self.editor] },
            activate: { self.activated.append($0); return true }, poll: { polls += 1 })
        let denied = await workspace.focus(link, from: beckon)
        XCTAssertEqual(denied, .declined("Editor"))
        XCTAssertEqual(polls, 24)
        XCTAssertEqual(activated, [editor])
        workspace.poll = { self.foreground = self.editor }
        let success = await workspace.focus(link, from: beckon)
        XCTAssertEqual(success, .focused("Editor"))
        let same = await workspace.focus(link, from: editor)
        XCTAssertEqual(same, .focused("Editor"))
        XCTAssertEqual(activated, [editor, editor])
        let moved = await workspace.focus(link, from: beckon)
        XCTAssertNil(moved)
        XCTAssertEqual(activated.count, 2)
        foreground = beckon
        workspace.poll = { throw CancellationError() }
        let interrupted = await workspace.focus(link, from: beckon)
        XCTAssertNil(interrupted)
        XCTAssertEqual(activated.count, 3)
    }

    func testActivatingTheLinkedAppClearsOldNoticeWithoutReselectingTheLayer() async throws {
        for follow in [true, false] {
            try await run(follow: follow) { m, feed in
                self.accept = false
                m.receive(.activity(1, .layer(Fixture.second), 1, .ready, false, source: .sensor))
                await m.appFocusJob?.value
                XCTAssertEqual(m.appFocusResult, .declined("Editor"))
                await m.focused(.init(bundleID: self.editor.bundleID, path: "/Other/Editor.app", pid: 101))?.value
                XCTAssertEqual(m.appFocusResult, .declined("Editor"))
                self.foreground = self.editor
                await m.focused(self.editor)?.value
                XCTAssertNil(m.appFocusResult)
                m.receive(.activity(1, .layer(self.third), 2, .ready, false, source: .sensor))
                await m.appFocusJob?.value
                XCTAssertEqual(m.appFocusResult, .closed("Mail"))
                await m.focused(.init(bundleID: "example.mail", path: nil, pid: 101))?.value
                XCTAssertNil(m.appFocusResult)
                XCTAssertTrue(feed.selections.isEmpty)
            }
        }
    }

    func testPickerDoesNotTakeFocusBackIfTheUserMovedOn() async throws {
        try await run { m, _ in
            m.selectLayer(Fixture.second)
            m.receive(.activity(1, nil, 1, .changing(Fixture.second), false))
            self.foreground = .init(bundleID: "example.other", path: nil, pid: 77)
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .picker))
            XCTAssertNil(m.appFocusJob)
            XCTAssertTrue(self.activated.isEmpty)
        }
    }

    func testUnverifiedConnectionOrLinkToBeckonDoesNothing() async throws {
        try await run(configure: false) { m, _ in
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
            XCTAssertNil(m.appFocusJob)
        }
        try await run(own: editor.bundleID) { m, _ in
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
            XCTAssertNil(m.appFocusJob)
        }
        XCTAssertTrue(activated.isEmpty)
    }

    func testSensorFocusWorksWithoutAppFollowingAndDoesNotRepeat() async throws {
        try await run { m, feed in
            XCTAssertFalse(m.following)
            m.receive(.activity(1, .layer(Fixture.second), 5, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(m.appFocusResult, .focused("Editor"))
            m.receive(.activity(1, .layer(Fixture.second), 6, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(self.activated, [self.editor])
            XCTAssertEqual(self.settleDurations, [.milliseconds(600)])
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    func testLivePickerWaitsForExactConfirmationAndAppEchoDoesNotSwitchBack() async throws {
        try await run(follow: true) { m, feed in
            m.selectLayer(Fixture.second)
            XCTAssertEqual(feed.selections.count, 1)
            m.receive(.activity(1, nil, 1, .changing(Fixture.second), false))
            XCTAssertNil(m.appFocusJob)
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .picker))
            await m.appFocusJob?.value
            XCTAssertEqual(self.activated, [self.editor])
            XCTAssertTrue(self.settleDurations.isEmpty)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.count, 1)
            await m.focused(.init(bundleID: "example.mail", path: nil, pid: 101))?.value
            XCTAssertEqual(feed.selections.last?.position, self.third)
            m.receive(.activity(1, nil, 3, .changing(self.third, origin: .application), false))
            m.receive(.activity(1, .layer(self.third), 4, .ready, false, source: .application))
            XCTAssertNil(m.appFocusJob)
            XCTAssertNil(m.appFocusResult)
            XCTAssertEqual(self.activated.count, 1)
        }
    }

    private func activateEditorAndMoveOn(_ monitor: PadMonitor) async {
        monitor.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
        await monitor.appFocusJob?.value
        XCTAssertEqual(activated.last, editor)
        monitor.receive(.activity(1, .layer(Fixture.first), 3, .ready, false, source: .sensor))
    }

    func testEchoDoesNotSupersedeManualSelectionAndNextActivationIsDeliberate() async throws {
        try await run(follow: true) { m, feed in
            await self.activateEditorAndMoveOn(m)
            m.selectLayer(self.third)
            let manual = try XCTUnwrap(feed.selections.first)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.position), [self.third])
            XCTAssertTrue(manual.intent.current)
            await m.focused(self.beckon)?.value
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.position), [self.third, Fixture.second])
            XCTAssertFalse(manual.intent.current)
        }
    }

    func testEchoesForDifferentProcessesSurviveCyclingAndUnrelatedActivations() async throws {
        try await run(follow: true) { m, feed in
            let mail = FocusIdentity(bundleID: "example.mail", path: nil, pid: 13)
            self.candidates.append(mail)
            await self.activateEditorAndMoveOn(m)
            m.receive(.activity(1, .layer(self.third), 4, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(self.activated, [self.editor, mail])
            m.receive(.activity(1, .layer(Fixture.first), 5, .ready, false, source: .sensor))
            await m.focused(.init(bundleID: "other.app", path: nil, pid: 14))?.value
            await m.focused(self.editor)?.value
            await m.focused(mail)?.value
            XCTAssertTrue(feed.selections.isEmpty)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
        }
    }

    func testReplacementProcessAndExpiredOrDeclinedRequestsNeverSwallowForeground() async throws {
        try await run(follow: true) { m, feed in
            await self.activateEditorAndMoveOn(m)
            let replacement = FocusIdentity(bundleID: self.editor.bundleID, path: self.editor.path, pid: 99)
            await m.focused(replacement)?.value
            XCTAssertEqual(feed.selections.last?.intent.permission?.app.pid, replacement.pid)
            self.now += .seconds(3)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.last?.intent.permission?.app.pid, self.editor.pid)
        }
        try await run(follow: true) { m, feed in
            self.accept = false
            await self.activateEditorAndMoveOn(m)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
        }
    }

    func testEchoConsumedWhileBrowsingAndRetiredOnReconnect() async throws {
        try await run(follow: true) { m, feed in
            await self.activateEditorAndMoveOn(m)
            m.setBrowsing(true)
            await m.focused(self.editor)?.value
            XCTAssertTrue(feed.selections.isEmpty)
            m.setBrowsing(false)
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
        }
        try await run(follow: true) { m, feed in
            await self.activateEditorAndMoveOn(m)
            let layout = try XCTUnwrap(m.session.layout)
            m.receive(.link(.waiting))
            m.receive(.connected(2, .bluetooth, .success(layout)))
            m.receive(.activity(2, .layer(Fixture.first), 5, .ready, false))
            XCTAssertTrue(m.confirmMapping(try XCTUnwrap(m.mappingReview)))
            await m.focused(self.editor)?.value
            XCTAssertEqual(feed.selections.map(\.connection), [2])
        }
    }

    func testContactDoesNotClearAnExistingFocusWarning() async throws {
        try await run { m, _ in
            m.receive(.activity(1, .layer(self.third), 1, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(m.appFocusResult, .closed("Mail"))
            m.receive(.activity(1, Fixture.down, 2, .ready, true))
            XCTAssertEqual(m.appFocusResult, .closed("Mail"))
        }
    }

    func testFastSensorCycleOnlyActivatesLastApp() async throws {
        try await run { m, _ in
            let mail = FocusIdentity(bundleID: "example.mail", path: nil, pid: 13)
            self.candidates.append(mail)
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
            let discarded = m.appFocusJob
            m.receive(.activity(1, .layer(self.third), 25, .ready, false, source: .sensor))
            await discarded?.value
            await m.appFocusJob?.value
            XCTAssertEqual(self.activated, [mail])
        }
    }

    func testEachLayerFocusDelayReachesTheSensorTimer() async throws {
        let choices: [(LayerFocusDelay, Duration)] = [(.quick, .milliseconds(250)),
                                                    (.standard, .milliseconds(600)), (.relaxed, .seconds(1))]
        for (choice, expected) in choices {
            settleDurations.removeAll()
            activated.removeAll()
            try await run(delay: choice) { m, _ in
                m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
                XCTAssertEqual(m.session.active, Fixture.second)
                await m.appFocusJob?.value
                XCTAssertEqual(self.settleDurations, [expected])
                XCTAssertEqual(self.activated, [self.editor])
            }
        }
    }

    func testCyclingWithAnInFlightDelayActivatesOnlyTheFinalLayer() async throws {
        for source in [ConfirmedLayerChange.Source.sensor, .step] {
            activated.removeAll()
            settleDurations.removeAll()
            holdsSettles = true
            defer {
                holdsSettles = false
                pendingSettles.forEach { $0.resume() }
                pendingSettles.removeAll()
            }
            try await run(delay: .relaxed) { m, feed in
                let mail = FocusIdentity(bundleID: "example.mail", path: nil, pid: 13)
                self.candidates.append(mail)
                @MainActor func select(_ target: LayerPosition, time: Int) {
                    if source == .step {
                        m.stepLayer(target)
                        m.receive(.activity(1, nil, time, .changing(target, origin: .step), false))
                    }
                    m.receive(.activity(1, .layer(target), time + 1, .ready, false, source: source))
                    XCTAssertEqual(m.session.active, target)
                }
                select(Fixture.second, time: 10)
                let first = try XCTUnwrap(m.appFocusJob)
                for _ in 0..<1000 where self.pendingSettles.isEmpty { await Task.yield() }
                _ = try XCTUnwrap(self.pendingSettles.first)
                select(self.third, time: 12)
                let last = try XCTUnwrap(m.appFocusJob)
                for _ in 0..<1000 where self.pendingSettles.count < 2 { await Task.yield() }
                XCTAssertEqual(self.pendingSettles.count, 2)
                guard self.pendingSettles.count == 2 else { return }
                XCTAssertTrue(self.activated.isEmpty)
                self.pendingSettles.removeFirst().resume()
                await first.value
                XCTAssertTrue(self.activated.isEmpty)
                self.pendingSettles.removeFirst().resume()
                await last.value
                XCTAssertEqual(self.activated, [mail])
                XCTAssertEqual(self.settleDurations, [.seconds(1), .seconds(1)])
                if source == .step {
                    XCTAssertEqual(feed.selections.map(\.position), [Fixture.second, self.third])
                    XCTAssertTrue(feed.selections.allSatisfy { $0.intent.origin == .step && $0.intent.permission == nil })
                } else {
                    XCTAssertTrue(feed.selections.isEmpty)
                }
            }
        }
    }

    func testSavingDelayCancelsPendingFocusWithoutReschedulingOnForegroundChange() async throws {
        holdsSettles = true
        defer {
            holdsSettles = false
            pendingSettles.forEach { $0.resume() }
            pendingSettles.removeAll()
        }
        try await run { m, feed in
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
            let pending = try XCTUnwrap(m.appFocusJob)
            for _ in 0..<1000 where self.pendingSettles.isEmpty { await Task.yield() }
            _ = try XCTUnwrap(self.pendingSettles.first)
            var prefs = m.preferences
            prefs.layerFocusDelay = .relaxed
            let saved = await m.savePreferences(prefs, revision: m.settingsRevision)
            XCTAssertTrue(saved)
            XCTAssertEqual(m.preferences.layerFocusDelay, .relaxed)
            XCTAssertNil(m.appFocusJob)
            self.pendingSettles.removeFirst().resume()
            await pending.value
            let unrelated = FocusIdentity(bundleID: "example.other", path: nil, pid: 98)
            self.foreground = unrelated
            await m.focused(unrelated)?.value
            m.receive(.activity(1, .layer(Fixture.second), 3, .ready, false, source: .sensor))
            XCTAssertNil(m.appFocusJob)
            XCTAssertTrue(self.activated.isEmpty)
            XCTAssertEqual(self.settleDurations, [.milliseconds(600)])
            XCTAssertTrue(feed.selections.isEmpty)
        }
    }

    func testWrongPathClosedAmbiguousAndDeclinedCasesNeverLaunchOrRetry() async throws {
        try await run { m, _ in
            self.candidates = [.init(bundleID: self.editor.bundleID, path: "/Other/Editor.app", pid: 14)]
            m.receive(.activity(1, .layer(Fixture.second), 10, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(m.appFocusResult, .closed("Editor"))
            self.candidates = [.init(bundleID: "example.mail", path: nil, pid: 23),
                               .init(bundleID: "example.mail", path: nil, pid: 24)]
            m.receive(.activity(1, .layer(self.third), 20, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(m.appFocusResult, .ambiguous("Mail"))
            XCTAssertTrue(self.activated.isEmpty)
            self.candidates = [self.editor]
            self.accept = false
            m.receive(.activity(1, .layer(Fixture.second), 35, .ready, false, source: .sensor))
            await m.appFocusJob?.value
            XCTAssertEqual(m.appFocusResult, .declined("Editor"))
            XCTAssertEqual(self.activated, [self.editor])
        }
    }

    func testReconnectionHeldKeysBrowseSettingsAndTestsPreventFocus() async throws {
        try await run { m, _ in
            @MainActor func change(_ position: LayerPosition, _ held: Bool = false) {
                m.receive(.activity(1, .layer(position), 5, .ready, held, source: .sensor))
                XCTAssertNil(m.appFocusJob)
            }
            m.setBrowsing(true)
            change(Fixture.second)
            m.setBrowsing(false)
            m.openSettings()
            change(self.third)
            m.setEditing(false)
            m.test(PhysicalKey(position: self.third, number: 1))
            XCTAssertNotNil(m.testKey)
            change(Fixture.second)
            change(self.third, true)
            change(Fixture.second)
            m.receive(.activity(1, nil, 6, .changing(Fixture.first), false))
            m.receive(.activity(1, .layer(self.third), 7, .different, false))
            XCTAssertNil(m.appFocusJob)
            m.receive(.activity(1, .layer(Fixture.second), 8, .ready, false))
            XCTAssertNil(m.appFocusJob)
            let layout = try XCTUnwrap(m.session.layout)
            m.receive(.connected(2, .usb, .success(layout)))
            m.receive(.activity(2, .layer(Fixture.second), 9, .ready, false))
            m.receive(.activity(2, .layer(self.third), 12, .ready, false, source: .sensor))
            XCTAssertNil(m.appFocusJob)
            XCTAssertTrue(self.activated.isEmpty)
        }
    }

    func testDisconnectOrInterveningForegroundChangeCancelsPendingFocus() async throws {
        try await run { m, _ in
            m.receive(.activity(1, .layer(Fixture.second), 2, .ready, false, source: .sensor))
            self.foreground = .init(bundleID: "example.user", path: nil, pid: 21)
            await m.appFocusJob?.value
            XCTAssertTrue(self.activated.isEmpty)
            m.receive(.activity(1, .layer(Fixture.first), 3, .ready, false, source: .sensor))
            m.receive(.activity(1, .layer(Fixture.second), 4, .ready, false, source: .sensor))
            let job = try XCTUnwrap(m.appFocusJob)
            m.receive(.link(.waiting))
            await job.value
            XCTAssertTrue(self.activated.isEmpty)
        }
    }

    func testChangedSettingsBlockFocusBeforeTheWatchTimerFires() async throws {
        try await run { m, _ in
            m.receive(.activity(1, .layer(Fixture.second), 20, .ready, false, source: .sensor))
            try FileManager.default.removeItem(at: m.settingsURL)
            await m.appFocusJob?.value
            XCTAssertTrue(self.activated.isEmpty)
            XCTAssertFalse(m.mappingConfirmed)
            XCTAssertNotNil(m.settingsError)
        }
    }
}
