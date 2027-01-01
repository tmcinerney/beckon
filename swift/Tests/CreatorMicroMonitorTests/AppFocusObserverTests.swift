import AppKit
import XCTest
@testable import CreatorMicroMonitor

final class AppFocusObserverTests: XCTestCase {
    @MainActor
    func testOnlyTheActiveSubscriptionForTheFrontmostAppCanNotify() async {
        let center = NotificationCenter()
        let identity = FocusIdentity(bundleID: "fixture.app", path: "/App", pid: 7)
        var foreground: FocusIdentity? = identity
        var received = [FocusIdentity]()
        var observer: AppFocusObserver? = AppFocusObserver(
            center: center,
            identify: { $0.object as? FocusIdentity },
            frontmost: { foreground },
            onFocus: { received.append($0) })
        func post(_ value: FocusIdentity) {
            center.post(name: NSWorkspace.didActivateApplicationNotification, object: value)
        }
        post(identity)
        observer?.start()
        observer?.start()
        XCTAssertEqual(received, [])
        post(.init(bundleID: identity.bundleID, path: identity.path, pid: 6))
        post(identity)
        XCTAssertEqual(received, [identity])
        observer?.stop()
        post(identity)
        observer?.start()
        foreground = nil
        post(identity)
        foreground = identity
        post(identity)
        let released = ObserverReference(observer)
        observer = nil
        XCTAssertNil(released.value)
        post(identity)
        XCTAssertEqual(received, [identity, identity])
    }
}

private final class ObserverReference {
    weak var value: AppFocusObserver?
    init(_ value: AppFocusObserver?) { self.value = value }
}
