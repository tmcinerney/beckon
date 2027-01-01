import BeckonActions
import RexFocus
import XCTest
@testable import CreatorMicroMonitor

/// A different target shape from a pane. No app, URL or file is opened.
@MainActor
private final class Documents: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage)
    }
    let id = ActionID(rawValue: "notes.show")!
    let name = "Show note"
    let disclosure = "Reveals the selected note."
    let emptyMessage = "No notes"
    var reference: ActionReference { .init(action: id, parameters: ["note": "scratch:41"]) }
    var options: [ActionReference]?
    var available = true
    var requests = 0
    var discoveries = 0

    func title(for target: ActionReference) -> String? {
        target == reference ? "Scratch" : nil
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        discoveries += 1
        guard available else { throw Failure.unavailable }
        return (options ?? [reference]).map { candidate in
            AvailableAction(id: candidate, detail: "Local", state: "", help: "") { [self] in
                requests += 1
                guard available else { throw Failure.unavailable }
                return .completed
            }
        }
    }

    enum Failure: Error { case unavailable }
}

@MainActor
final class ActionLibraryTests: XCTestCase {
    typealias F = PinnedFixture

    func testLocalRegistrationsRequireOptInAndRevalidateOnRelaunch() async throws {
        let docs = Documents()
        let suite = "integration-discovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = try XCTUnwrap(ActionID(rawValue: "notes.directory"))
        var revision: UInt = 1
        var lookups = 0
        try await mixed(docs) { store in
            @MainActor func makeMonitor() -> PadMonitor {
                PadMonitor(store: store, integrationDefaults: defaults, discoverIntegrations: {
                    lookups += 1
                    return [Integration(id: id, revision: revision, name: "Notebook", summary: "Show a note",
                                        actions: [docs.id]) { [docs] }]
                }) { _ in NoLayerWritesFeed() }
            }
            let monitor = makeMonitor()
            defer { monitor.stop() }
            await monitor.loadPreferences()
            await monitor.refreshIntegrations()
            XCTAssertEqual(lookups, 0, "Ordinary launches should not query unused providers.")
            monitor.openSettings()
            await monitor.refreshIntegrations()
            XCTAssertEqual(lookups, 1)
            let original = monitor.integrationSettings
            let entry = try XCTUnwrap(monitor.registry(for: original).integrations.first)
            XCTAssertFalse(original.includes(entry))
            XCTAssertNil(monitor.bindings.descriptor(for: docs.reference))
            var draft = original
            draft.set(entry, enabled: true)
            try monitor.saveIntegrations(draft, replacing: original)
            monitor.setEditing(false)

            let restored = makeMonitor()
            defer { restored.stop() }
            await restored.loadPreferences()
            XCTAssertEqual(lookups, 2)
            XCTAssertNotNil(restored.bindings.descriptor(for: docs.reference))
            revision = 2
            let changed = makeMonitor()
            defer { changed.stop() }
            await changed.loadPreferences()
            XCTAssertEqual(lookups, 3)
            XCTAssertNil(changed.bindings.descriptor(for: docs.reference))
            XCTAssertEqual(changed.preferences.bindings, monitor.preferences.bindings)
            XCTAssertEqual(docs.requests, 0)
            XCTAssertEqual(docs.discoveries, 0)
        }
    }

    func testLateLocalLookupCannotRunAfterCancelAndReopen() async throws {
        let docs = Documents()
        let entry = Integration(id: docs.id, name: "Notebook", summary: "Show a note", actions: [docs.id]) { [docs] }
        try await mixed(docs) { store in
            var pending: CheckedContinuation<[Integration], Never>?
            let monitor = PadMonitor(store: store, discoverIntegrations: {
                await withCheckedContinuation { pending = $0 }
            }) { _ in NoLayerWritesFeed() }
            defer { monitor.stop() }
            await monitor.loadPreferences()
            monitor.openSettings()
            let first = Task { await monitor.refreshIntegrations() }
            for _ in 0..<100 where pending == nil { await Task.yield() }
            monitor.setEditing(false)
            monitor.openSettings()
            try XCTUnwrap(pending).resume(returning: [entry])
            await first.value
            XCTAssertTrue(monitor.registry(for: .init()).integrations.isEmpty)
        }
    }

    func testOptInOnlyOnThisMacKeepsPinsAndInvalidatesOlderReviews() async throws {
        let docs = Documents()
        let suite = "integration-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let extensionID = try XCTUnwrap(ActionID(rawValue: "demo.notes"))
        let entry = Integration(id: extensionID, name: "Notebook", summary: "Show a note", actions: [docs.id]) {
            [docs]
        }
        try await mixed(docs) { store in
            let original = try Data(contentsOf: store.url)
            let monitor = PadMonitor(store: store, providers: [RexActions(RecordingRexClient())],
                                     integrations: [entry], integrationDefaults: defaults) { _ in NoLayerWritesFeed() }
            await monitor.loadPreferences()
            monitor.start()
            monitor.receive(.connected(1, .bluetooth, .success(try Fixture.layout())))
            monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
            let before = try await monitor.prepareBindings()
            XCTAssertNil(before.rows.first { $0.id == F.second }?.option)
            XCTAssertEqual(docs.discoveries, 0)
            XCTAssertEqual(monitor.bindings.title(for: docs.reference), "Notebook · Off")
            let originalSelection = monitor.integrationSettings
            var draft = originalSelection
            draft.set(entry, enabled: true)
            XCTAssertThrowsError(try monitor.saveIntegrations(draft, replacing: originalSelection))
            monitor.openSettings()
            let choices = try await monitor.picker(for: draft).discover(resolving: monitor.preferences.bindings)
            XCTAssertTrue(choices.contains { $0.id == docs.id })
            XCTAssertEqual(docs.requests, 0)
            monitor.setEditing(false)
            XCTAssertEqual(monitor.integrationSettings, originalSelection, "Cancel discards opt-in")
            monitor.openSettings()
            try monitor.saveIntegrations(draft, replacing: originalSelection)
            monitor.setEditing(false)
            XCTAssertEqual(LocalIntegrations(native: [], bundled: [entry], defaults: defaults).selection, draft)
            XCTAssertFalse(monitor.canEnable(before))
            let live = try await monitor.prepareBindings()
            XCTAssertEqual(live.count, 3)
            let enabled = await monitor.enableBindings(live)
            XCTAssertTrue(enabled)
            await tap(monitor, 2, at: 900)
            XCTAssertEqual(docs.requests, 1)
            let count = docs.discoveries
            monitor.openSettings()
            try monitor.saveIntegrations(originalSelection, replacing: draft)
            monitor.setEditing(false)
            XCTAssertFalse(monitor.canEnable(live))
            XCTAssertFalse(monitor.bindings.enabled)
            let remaining = try await monitor.prepareBindings()
            XCTAssertEqual(remaining.count, 2)
            XCTAssertEqual(docs.discoveries, count)
            XCTAssertEqual(try Data(contentsOf: store.url), original)
            monitor.stop()
        }
    }

    func testEmptyCatalogConflictingNamesAndIncorrectFactoriesAreInert() async throws {
        let docs = Documents()
        let other = try XCTUnwrap(ActionID(rawValue: "demo.other"))
        let first = Integration(id: docs.id, name: "First", summary: "", actions: [docs.id]) { [docs] }
        let alias = Integration(id: other, name: "Alias", summary: "", actions: [docs.id]) { [docs] }
        let wrong = Integration(id: other, name: "Wrong", summary: "", actions: [other]) { [docs] }
        for entries in [[], [first, first], [first, alias], [wrong]] {
            let library = IntegrationRegistry(native: [], optional: entries).library(enabling: [docs.id, other])
            let result = try await library.discover()
            XCTAssertTrue(result.groups.isEmpty)
        }
        XCTAssertEqual(docs.discoveries, 0)
        let base = IntegrationRegistry(native: [docs], optional: [alias])
        XCTAssertEqual(base.conflicts, [alias.id])
        let result = try await base.library(enabling: [alias.id]).discover()
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(docs.discoveries, 1)
    }

    private func loaded(_ providers: [any ActionProvider], store: PadPreferenceStore) async throws -> PadMonitor {
        let monitor = PadMonitor(store: store, providers: providers) { _ in NoLayerWritesFeed() }
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(try Fixture.layout())))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        return monitor
    }

    private func tap(_ monitor: PadMonitor, _ number: Int, at time: Int) async {
        let route = "SA_\(number)"
        monitor.receive(.activity(1, .edge(route: route, down: true), time, .ready, true))
        monitor.receive(.activity(1, .edge(route: route, down: false), time + 70, .ready, false))
        await monitor.bindings.job?.value
    }

    private func mixed(_ docs: Documents, _ check: (PadPreferenceStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appending(path: "pad-layout.json"))
        let layout = try Fixture.layout()
        var settings = PadPreferences.initial
        XCTAssertTrue(settings.bind(F.one.reference, to: F.first, in: layout))
        XCTAssertTrue(settings.bind(F.one.reference, to: F.second, in: layout))
        XCTAssertTrue(settings.bind(F.two.reference, to: F.otherLayer, in: layout))
        XCTAssertTrue(settings.bind(docs.reference, to: F.second, in: layout))
        _ = try store.save(settings, replacing: store.load())
        let reloaded = try store.load().preferences
        XCTAssertEqual(reloaded.bindings.map(\.target), [F.one.reference, docs.reference, F.two.reference])
        try await check(store)
    }

    func testWithdrawalLeavesOnlyTheReviewedAvailablePinsEnabled() async throws {
        let docs = Documents()
        let rex = RecordingRexClient()
        try await mixed(docs) { store in
            let original = try Data(contentsOf: store.url)
            docs.available = false
            for providers: [any ActionProvider] in [[RexActions(rex)], [docs, RexActions(rex)]] {
                let monitor = try await loaded(providers, store: store)
                defer { monitor.stop() }
                let review = try await monitor.prepareBindings()
                XCTAssertEqual(review.count, 2)
                XCTAssertEqual(review.rows.count, 3)
                XCTAssertNil(review.rows[1].option)
                XCTAssertEqual(review.disclosures, [RexActions(rex).disclosure])
                XCTAssertEqual(review.unavailable.count, providers.count - 1)
                let enabled = await monitor.enableBindings(review)
                XCTAssertTrue(enabled)
                await tap(monitor, 2, at: 10)
                await tap(monitor, 1, at: 100)
            }
            XCTAssertEqual(docs.requests, 0)
            XCTAssertEqual(rex.requests, [F.one, F.one])
            XCTAssertEqual(try Data(contentsOf: store.url), original)
        }
    }

    func testFailurePausesTheFailedIntegrationAndKeepsOtherReviewedActions() async throws {
        let docs = Documents()
        let rex = RecordingRexClient()
        try await mixed(docs) { store in
            let monitor = try await loaded([docs, RexActions(rex)], store: store)
            defer { monitor.stop() }
            let enabled = try await monitor.enableBindings(monitor.prepareBindings())
            XCTAssertTrue(enabled)
            docs.available = false
            await tap(monitor, 2, at: 1)
            if case .failed = monitor.bindings.result {} else { XCTFail("Expected feedback on failure") }
            XCTAssertEqual(monitor.bindings.active.map(\.target), [F.one.reference, F.two.reference])
            docs.available = true
            await tap(monitor, 2, at: 101)
            await tap(monitor, 1, at: 201)
            XCTAssertEqual(docs.requests, 1, "Recovery alone must not restore approval.")
            XCTAssertEqual(rex.requests, [F.one])
        }
    }

    func testReviewCannotCarryExecutablesToAnotherMonitorWithIdenticalSettings() async throws {
        let docs = Documents()
        try await mixed(docs) { store in
            let first = try await loaded([docs], store: store)
            let other = try await loaded([RexActions(RecordingRexClient())], store: store)
            defer { first.stop(); other.stop() }
            let review = try await first.prepareBindings()
            XCTAssertFalse(other.canEnable(review))
            let enabled = await other.enableBindings(review)
            XCTAssertFalse(enabled)
            await tap(other, 2, at: 1)
            XCTAssertEqual(docs.requests, 0)
        }
    }

    func testAmbiguousProvidersAndTargetsAreNeverOffered() async throws {
        let docs = Documents()
        let rex = RexActions(RecordingRexClient())
        let duplicate = ActionLibrary([docs, rex, Documents()])
        let groups = try await duplicate.discover().groups
        XCTAssertEqual(groups.map(\.id), [rex.id])
        docs.options = [docs.reference, docs.reference, F.one.reference, .init(action: docs.id, parameters: [:])]
        let choices = try await ActionLibrary([docs, rex]).discover(only: [docs.id]).groups
        XCTAssertEqual(choices.count, 1)
        XCTAssertTrue(choices[0].options.isEmpty)
    }
}
