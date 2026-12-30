import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class OfflineWindowTests: XCTestCase, OffscreenControls {
    func testColdStartWithoutLayoutExplainsConnectionAndRecoveryWithoutShowingFakeKeys() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        let screen = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 778, height: 576))
        defer { screen.close() }
        try await screen.settle()
        try screen.captureFixture("Waiting")
        for (link, instruction) in [(PadLink.waiting, "Connect over USB"), (.otherController, "Quit ChatGPT Desktop or Input if open"),
                                    (.needsAccess, "Input Monitoring"), (.unavailable, "Try again"),
                                    (.multiple, "one connection"), (.stopped, "Start listening")] {
            monitor.receive(.link(link))
            try await screen.settle()
            let fields = text(in: screen.host)
            XCTAssertTrue(fields.contains { $0.contains(instruction) }, "\(link): \(fields)")
            if link == .otherController {
                XCTAssertTrue(fields.contains("Listening blocked"))
                XCTAssertNotNil(try control("Try again", .button, screen.host))
            }
            XCTAssertFalse(fields.contains("Key 1"))
            XCTAssertFalse(fields.contains("Edit keys"))
            XCTAssertFalse(fields.contains("Test gestures"))
            if link == .needsAccess { try screen.captureFixture("Needs-access") }
        }
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testConnectedWithoutUsableMappingShowsRecoveryInsteadOfBrokenEditor() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        let screen = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 778, height: 576))
        defer { screen.close() }
        for problem in [InputLayout.Problem.missing, .invalid, .ambiguous, .changed] {
            monitor.receive(.connected(1, .bluetooth, .failure(problem)))
            try await screen.settle()
            let fields = text(in: screen.host)
            XCTAssertFalse(fields.contains("Key 1"))
            XCTAssertTrue(fields.contains { $0.contains("Input") })
            XCTAssertNotNil(try control("Reload layout", .button, screen.host))
            if problem == .ambiguous { try screen.captureFixture("Ambiguous") }
        }
    }

    func testColdCacheNeverAttachesToMonitorOrSelectsALayer() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        let saved = fixture.layout
        let screen = OffscreenWindow(PreviewWindow(monitor: monitor, readOffline: { .success(saved) })
            .environment(\.accessibilityEnabled, true), size: .init(width: 778, height: 576))
        defer { screen.close() }
        try await screen.settle()
        try await press("2 · Editing", .button, in: screen)
        XCTAssertTrue(text(in: screen.host).contains("Offline · Read-only"))
        XCTAssertNil(monitor.session.layout)
        XCTAssertNil(monitor.mappingReview)
        XCTAssertFalse(monitor.canReviewBindings)
        fixture.connect(1, withoutSecondLayer: true)
        try await screen.settle()
        XCTAssertFalse(text(in: screen.host).contains("2 · Editing"))
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testUnplugAllowsOnlyInspectionThenReconnectionFollowsThePad() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        let screen = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 778, height: 576))
        defer { screen.close() }
        try await screen.settle()
        monitor.receive(.link(.waiting))
        try await screen.settle()
        try await press("2 · Editing", .button, in: screen)
        try await press("Key 1", .button, in: screen)
        try screen.captureFixture("Offline")
        let fields = text(in: screen.host)
        XCTAssertTrue(fields.contains("Offline · Read-only"))
        XCTAssertFalse(fields.contains { $0.hasPrefix("Switch pad to") || $0.hasPrefix("Edit binding") })
        XCTAssertFalse(fields.contains("Test gestures"))
        XCTAssertNil(monitor.session.active)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        fixture.connect(2)
        try await screen.settle()
        XCTAssertEqual(try control("1 · Home", .button, screen.host).isAccessibilitySelected?(), true)
        XCTAssertFalse(text(in: screen.host).contains("Offline · Read-only"))
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }
}
