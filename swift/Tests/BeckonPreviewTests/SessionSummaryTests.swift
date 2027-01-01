import AppKit
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class SessionSummaryTests: XCTestCase, OffscreenControls {
    func testAgentEntryIsVisibleInActivityWithoutOpeningAnotherPanel() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let position = DailySetupFixture.layer
        let activity = OffscreenWindow(DeviceActivity(monitor: monitor).environment(\.accessibilityEnabled, true),
                                       size: .init(width: 394, height: 326))
        defer { activity.close() }
        func reply(_ key: Int, _ status: GlowStatus) {
            let light = AgentLightReceipt(batch: 1, key: key, request: key)
            monitor.receive(.agentLight(1, position, light, status))
        }
        reply(2, .sent)
        reply(1, .sent)
        try await activity.settle()
        XCTAssertFalse(text(in: activity.host).joined(separator: " ").contains("stay dark"))
        reply(1, .accepted)
        try await activity.settle()
        let before = text(in: activity.host).joined(separator: " ")
        XCTAssertTrue(before.contains("Agent lights on entry · Layer \(position.layer)"))
        XCTAssertTrue(before.contains("Key 1 · Acknowledged"))
        XCTAssertTrue(before.contains("Key 2 · Waiting"))
        XCTAssertTrue(before.contains("stay dark"))
        let accepted = try XCTUnwrap(monitor.outcomes.agentLights)
        XCTAssertTrue(accepted.accessibilitySummary(on: .bluetooth).contains("stay dark"))
        XCTAssertFalse(accepted.accessibilitySummary(on: .usb).contains("stay dark"))
        XCTAssertFalse(accepted.accessibilitySummary(on: nil).contains("stay dark"))
        reply(2, .accepted)
        try await activity.settle()
        XCTAssertTrue(text(in: activity.host).joined(separator: " ").contains("Keys 1, 2 · Acknowledged"))
        try activity.captureFixture("Agent-receipts")
        try await press("Summary…", .link, in: activity)
        XCTAssertTrue(text(in: activity.host).joined(separator: " ").contains("Keys 1, 2 · Acknowledged"))
        XCTAssertTrue(text(in: activity.host).joined(separator: " ").contains("stay dark"))
        monitor.resetCounts()
        try await activity.settle()
        XCTAssertFalse(text(in: activity.host).joined(separator: " ").contains("Agent lights on entry"))
        XCTAssertFalse(text(in: activity.host).joined(separator: " ").contains("stay dark"))
    }

    func testNoReplyIsDistinctFromUnavailableDeclinedAndAcknowledged() {
        let statuses: [GlowStatus] = [.sent, .accepted, .unconfirmed, .unavailable, .rejected]
        let labels = statuses.map { KeyLightReport(restoring: false, count: 1, status: $0).summary }
        XCTAssertEqual(Set(labels).count, statuses.count)
        XCTAssertEqual(Set(statuses.map(\.keyDescription)).count, statuses.count)
        XCTAssertEqual(labels[2], "1 key light · Update unconfirmed")
        XCTAssertTrue(GlowStatus.rejected.keyDescription.contains("Reconnect"))
        XCTAssertFalse(GlowStatus.unconfirmed.keyDescription.contains("Reconnect"))
    }

    func testOnlyAnonymousCountsSurviveReconnectionAndClearResetsEveryCounter() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let report = monitor.outcomes
        report.record(.failed("Private error"))
        report.record(.submitted("Private shortcut"))
        report.record(.selectedInBackground("Private pane"))
        report.record(.focused("Private session"))
        report.record(.holding("Private action"))
        report.releasedOnInterruption()
        monitor.receive(.keyLighting(1, DailySetupFixture.layer, .init(restoring: true, count: 2, status: .rejected)))
        monitor.receive(.link(.waiting))
        monitor.receive(.connected(2, .usb, .success(fixture.layout)))
        monitor.receive(.activity(2, .layer(DailySetupFixture.layer), 0, .ready, false))
        monitor.receive(.keyLighting(1, DailySetupFixture.layer, .init(restoring: true, count: 2, status: .accepted)))
        XCTAssertNil(report.lastRestore)
        let window = OffscreenWindow(SessionSummary(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 394, height: 470))
        defer { window.close() }
        try await window.settle()
        let labels = text(in: window.host)
        for label in ["1 in front · 1 in background", "Requests submitted", "Released on interruption",
                      "Failed or unconfirmed actions", "No requests yet"] {
            XCTAssertTrue(labels.contains { $0.contains(label) }, "Missing \(label)")
        }
        XCTAssertFalse(labels.contains { $0.contains("Private") })
        monitor.resetCounts()
        XCTAssertEqual(report.counts, .init())
    }
}
