import Foundation
import XCTest
@testable import CreatorMicroMonitor

private final class DelayedFeed: PadFeed {
    var drained: (@MainActor @Sendable () -> Void)?
    func select(_ request: LayerSelection) {}
    @MainActor func stop(whenDrained done: @escaping @MainActor @Sendable () -> Void) { drained = done }
}

final class DeviceLifecycleTests: XCTestCase {
    @MainActor
    func testRapidRestartWaitsForTheOldManagerAndStopCancelsQueuedRestart() async throws {
        var opened = [DelayedFeed]()
        let monitor = PadMonitor { _ in
            let feed = DelayedFeed()
            opened.append(feed)
            return feed
        }
        monitor.start()
        monitor.stop()
        monitor.start()
        monitor.start()
        XCTAssertEqual(opened.count, 1)
        try XCTUnwrap(opened[0].drained)()
        XCTAssertEqual(opened.count, 2)
        monitor.stop()
        monitor.start()
        monitor.stop()
        try XCTUnwrap(opened[1].drained)()
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(monitor.session.link, .stopped)
    }
}
