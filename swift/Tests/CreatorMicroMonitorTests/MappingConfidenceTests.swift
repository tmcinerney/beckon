import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class MappingConfidenceTests: XCTestCase {
    @MainActor
    func testStagedReviewCannotOptInAfterReconnectOrAfterAnOutsideEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let layout = try Fixture.layout()
        let monitor = PadMonitor(store: store) { _ in MappingFeed() }
        defer { monitor.stop() }
        await monitor.loadPreferences()
        monitor.start()
        func attach(_ token: UInt64) {
            monitor.receive(.connected(token, .bluetooth, .success(layout)))
            monitor.receive(.activity(token, .layer(Fixture.first), 1, .ready, false))
        }
        attach(1)
        monitor.openSettings()
        let revision = try XCTUnwrap(monitor.settingsRevision)
        var draft = monitor.preferences
        draft.setFollowing(true, layout: layout)
        let expired = try XCTUnwrap(monitor.mappingReview)
        attach(2)
        XCTAssertEqual(monitor.settingsSaveDecision(draft, revision: revision, confirming: expired).outcome,
                       .blocked(.reviewChanged))
        let stale = await monitor.savePreferences(draft, revision: revision, confirming: expired)
        XCTAssertFalse(stale)
        XCTAssertFalse(try store.load().exists)
        XCTAssertFalse(monitor.mappingConfirmed)
        let fresh = try XCTUnwrap(monitor.mappingReview)
        XCTAssertTrue(monitor.settingsSaveDecision(draft, revision: revision, confirming: fresh).canSave)
        XCTAssertEqual(monitor.settingsSaveDecision(monitor.preferences, revision: revision, confirming: fresh).outcome,
                       .blocked(.noLayerSettings))
        let saved = await monitor.savePreferences(draft, revision: revision, confirming: fresh)
        XCTAssertTrue(saved)
        XCTAssertEqual(try store.load().preferences, draft)
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.following)
        monitor.setEditing(false)
        XCTAssertTrue(monitor.following)
        attach(3)
        monitor.openSettings()
        let last = try XCTUnwrap(monitor.mappingReview)
        _ = try store.save(.initial, replacing: store.load())
        let confirmed = await monitor.savePreferences(draft, revision: monitor.settingsRevision, confirming: last)
        XCTAssertFalse(confirmed)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertNil(monitor.settingsRevision)
        XCTAssertEqual(try store.load().preferences, .initial)
    }

    @MainActor
    func testSavedOptInDoesNotConfirmTheConnectedPadsLayerOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PadPreferenceStore(url: root.appendingPathComponent("beckon/pad-layout.json"))
        let layout = try Fixture.layout()
        var settings = PadPreferences()
        settings.setFollowing(true, layout: layout)
        _ = try store.save(settings, replacing: store.load())
        let monitor = PadMonitor(store: store) { _ in MappingFeed() }
        monitor.start()
        defer { monitor.stop() }
        await monitor.loadPreferences()
        monitor.receive(.connected(1, .usb, .success(layout)))
        monitor.receive(.activity(1, .layer(Fixture.first), 1, .ready, false))
        XCTAssertFalse(monitor.following, "A matching file and position are insufficient")
        let initial = try XCTUnwrap(monitor.mappingReview)
        XCTAssertTrue(monitor.confirmMapping(initial))
        XCTAssertTrue(monitor.following)
        monitor.receive(.link(.waiting))
        monitor.receive(.connected(2, .bluetooth, .success(layout)))
        monitor.receive(.activity(2, .layer(Fixture.first), 10, .ready, false))
        XCTAssertFalse(monitor.following, "Reconnection requires checking this pad again")
        XCTAssertFalse(monitor.confirmMapping(initial))
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        monitor.receive(.activity(2, nil, 11, .layoutChanged, false))
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.canConfirmMapping)
    }
}

private final class MappingFeed: PadFeed {
    func select(_ request: LayerSelection) {}
}
