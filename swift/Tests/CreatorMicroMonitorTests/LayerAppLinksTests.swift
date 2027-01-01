import AppActivation
import BeckonActions
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class LayerAppLinksTests: XCTestCase {
    private let third = LayerPosition(profile: 0, layer: 3)
    private let other = LayerPosition(profile: 1, layer: 2)
    private let path = "/Applications/Test.app"

    private func target(_ bundle: String = "test.example", path: String? = nil) -> ActionReference {
        .init(action: FocusAppActions.actionID, parameters: ["bundleID": bundle, "path": path ?? self.path])
    }

    private func layout() throws -> InputLayout {
        let row = #"{"name":"Link","linkedAppId":1,"layout":{"keymap":[["SA_1","B"],["C","D","E","F"],["G","H","I","J"],["K","L","M"]]}}"#
        let free = row.replacingOccurrences(of: #""linkedAppId":1,"#, with: "")
        let data = Data("""
        {"linkedApps":[{"id":1,"name":"Writer","process":"test.writer"}],
         "profiles":[{"name":"A","layers":[\(free),\(row),\(free)]},{"name":"B","layers":[\(free),\(row)]}]}
        """.utf8)
        return try InputLayout(keymap: data, actions: Fixture.actions)
    }

    func testDefaultsOverridesAndUnlinkAreLocalToOneProfileAndOnePath() throws {
        let map = try layout()
        var prefs = PadPreferences.initial
        func links(_ profile: Int = 0) -> LayerAppLinks { LayerAppLinks(map, profile: profile, preferences: prefs) }
        XCTAssertEqual(links().name(at: Fixture.second), "Writer")
        XCTAssertTrue(prefs.setApp(.app(target()), at: Fixture.second, in: map))
        XCTAssertTrue(prefs.hasCustomLinks)
        XCTAssertFalse(prefs.hasActiveLayerSettings)
        XCTAssertEqual(links().name(at: Fixture.second), "Test")
        XCTAssertNil(links().layer(for: .init(bundleID: "test.writer", path: path, pid: 3)))
        XCTAssertEqual(links().layer(for: .init(bundleID: "test.example", path: path, pid: 4)), Fixture.second)
        XCTAssertNil(links().layer(for: .init(bundleID: "test.example", path: nil, pid: 5)))
        XCTAssertNil(links().layer(for: .init(bundleID: "test.example", path: "/Other/Test.app", pid: 6)))
        XCTAssertEqual(links(1).name(at: other), "Writer")
        XCTAssertTrue(prefs.setApp(.unlinked, at: Fixture.second, in: map))
        XCTAssertNil(links().name(at: Fixture.second))
        XCTAssertEqual(map.linkedApplicationName(at: Fixture.second), "Writer")
        XCTAssertTrue(prefs.setApp(.input, at: Fixture.second, in: map))
        XCTAssertEqual(prefs, .initial)
        XCTAssertEqual(links().name(at: Fixture.second), "Writer")
    }

    func testAConflictingWildcardOrLocalLinkIsNeverResolvedInEitherDirection() throws {
        var prefs = PadPreferences.initial
        let map = try layout()
        func links() -> LayerAppLinks { LayerAppLinks(map, profile: 0, preferences: prefs) }
        let app = FocusIdentity(bundleID: "test.writer", path: path, pid: 50)
        XCTAssertTrue(prefs.setApp(.app(target("test.writer")), at: Fixture.first, in: map))
        XCTAssertEqual(links().conflicts, [Fixture.first, Fixture.second])
        XCTAssertNil(links().app(at: Fixture.first))
        XCTAssertNil(links().app(at: Fixture.second))
        XCTAssertNil(links().layer(for: app))
        XCTAssertTrue(prefs.setApp(.unlinked, at: Fixture.second, in: map))
        XCTAssertEqual(links().layer(for: app), Fixture.first)
        XCTAssertTrue(prefs.setApp(.app(target("test.writer")), at: third, in: map))
        XCTAssertEqual(links().conflicts, [Fixture.first, third])
        XCTAssertNil(links().layer(for: app))
        XCTAssertTrue(prefs.setApp(.app(target("test.writer", path: "/Other/Test.app")), at: third, in: map))
        XCTAssertTrue(links().conflicts.isEmpty)
        XCTAssertEqual(links().layer(for: app), Fixture.first)
    }

    func testRoundTripRejectsDuplicateFieldsTargetsAndInvalidPositions() throws {
        let map = try layout()
        var prefs = PadPreferences.initial
        XCTAssertFalse(prefs.setApp(.unlinked, at: .init(profile: 0, layer: 7), in: map))
        XCTAssertFalse(prefs.setApp(.app(target(path: "../Test.app")), at: Fixture.first, in: map))
        XCTAssertTrue(prefs.setApp(.unlinked, at: Fixture.second, in: map))
        XCTAssertTrue(prefs.setApp(.app(target()), at: Fixture.first, in: map))
        XCTAssertTrue(prefs.setApp(.app(target()), at: other, in: map))
        func data(_ prefs: PadPreferences) throws -> Data { try JSONEncoder().encode(PadPreferenceDocument(prefs)) }
        XCTAssertEqual(try PadPreferenceDocument.decode(data(prefs)), prefs)
        let string = String(decoding: try data(prefs), as: UTF8.self)
        for replacement in [#""layer":7"#, #""extra":1,"layer":1"#, #""layer":1,"layer":1"#] {
            let invalid = string.replacingOccurrences(of: #""layer":1"#, with: replacement)
            XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(invalid.utf8)))
        }
        let wrongID = string.replacingOccurrences(of: "application.focus", with: "other.provider")
        XCTAssertThrowsError(try PadPreferenceDocument.decode(Data(wrongID.utf8)))
        prefs.linkOverrides.append(prefs.linkOverrides[0])
        XCTAssertThrowsError(try PadPreferenceDocument.decode(data(prefs)))
    }

    func testStaleLayoutAndOfflineEditingCannotEnableNewLinks() throws {
        var prefs = PadPreferences.initial
        let map = try layout()
        let other = try Fixture.layout()
        XCTAssertTrue(prefs.setApp(.app(target()), at: Fixture.second, in: map))
        XCTAssertFalse(prefs.canSaveOffline(over: .initial))
        XCTAssertTrue(prefs.needsReview(for: other))
        XCTAssertFalse(prefs.setApp(.app(target()), at: Fixture.first, in: other))
        XCTAssertNil(LayerAppLinks(other, profile: 0, preferences: prefs).name(at: Fixture.second))
        var invalid = prefs
        invalid.linkOverrides.append(.init(profile: 5, layer: 1, application: nil))
        XCTAssertTrue(invalid.needsReview(for: map))
        var saved = prefs
        prefs.useInputLinks()
        XCTAssertTrue(prefs.canSaveOffline(over: saved))
        XCTAssertFalse(prefs.needsReview(for: other))
        saved.setFollowing(true, layout: map)
        saved.clearLayerSettings()
        XCTAssertEqual(saved, .initial)
    }

    @MainActor
    func testOneSavedLinkDrivesFocusAndFollowingOnlyAfterReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let map = try layout()
        let store = PadPreferenceStore(url: root.appendingPathComponent("layout.json"))
        var settings = PadPreferences.initial
        settings.setFollowing(true, layout: map)
        settings.setFocusing(true, layout: map)
        _ = try store.save(settings, replacing: store.load())
        let feed = RecordingPadFeed()
        let app = FocusIdentity(bundleID: "test.example", path: path, pid: 41)
        var front = FocusIdentity(bundleID: "test.preview", path: nil, pid: 4)
        var activations = [FocusIdentity]()
        let workspace = LayerAppWorkspace(frontmost: { front }, running: { _ in [app] },
                                          activate: { activations.append($0); front = $0; return true },
                                          settle: { _ in }, poll: {})
        let monitor = PadMonitor(store: store, ownBundleID: front.bundleID, appWorkspace: workspace) {
            feed.emit = $0
            return feed
        }
        defer { monitor.stop() }
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(map)))
        monitor.receive(.activity(1, .layer(Fixture.first), 0, .ready, false))
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        XCTAssertTrue(settings.setApp(.app(target()), at: Fixture.second, in: map))
        let saved = await monitor.savePreferences(settings, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        XCTAssertFalse(monitor.mappingConfirmed)
        await monitor.focused(app)?.value
        XCTAssertTrue(feed.selections.isEmpty)
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        await monitor.focused(.init(bundleID: "test.writer", path: nil, pid: 42))?.value
        XCTAssertTrue(feed.selections.isEmpty)
        await monitor.focused(app)?.value
        XCTAssertEqual(feed.selections.map(\.position), [Fixture.second])
        monitor.receive(.activity(1, .layer(Fixture.second), 100, .ready, false, source: .application))
        XCTAssertTrue(activations.isEmpty)
        monitor.receive(.activity(1, .layer(Fixture.first), 200, .ready, false, source: .sensor))
        monitor.receive(.activity(1, .layer(Fixture.second), 300, .ready, false, source: .sensor))
        await monitor.appFocusJob?.value
        XCTAssertEqual(activations, [app])
    }
}
