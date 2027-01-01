import AppKit
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class LayerActivationTests: XCTestCase {
    // Use a live process only for identity checks. No test requests actual focus.
    private func process() throws -> (NSRunningApplication, FocusIdentity) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
            .first(where: { !$0.isTerminated && $0.activationPolicy == .regular }),
              let identity = FocusIdentity.identify(app), identity.path != nil else {
            throw XCTSkip("Needs a regular desktop process identity.")
        }
        return (app, identity)
    }

    func testBackgroundSensorTargetsOnlyTheRunningCopyOnce() async throws {
        let (app, identity) = try process()
        var calls = 0
        let success = await LayerAppWorkspace.requestActivation(identity, fromForeground: false) { url, options in
            calls += 1
            XCTAssertEqual(url, app.bundleURL)
            XCTAssertTrue(options.activates)
            XCTAssertFalse(options.createsNewApplicationInstance)
            XCTAssertFalse(options.allowsRunningApplicationSubstitution)
            XCTAssertFalse(options.promptsUserIfNeeded)
            XCTAssertFalse(options.addsToRecentItems)
            return app
        }
        XCTAssertTrue(success)
        XCTAssertEqual(calls, 1)
    }

    func testWrongBundlePathOrMissingPIDNeverAsksWorkspaceToOpenAnything() async throws {
        let (app, identity) = try process()
        let mismatches = [
            FocusIdentity(bundleID: "example.other", path: identity.path, pid: identity.pid),
            FocusIdentity(bundleID: identity.bundleID, path: "/Other.app", pid: identity.pid),
            FocusIdentity(bundleID: identity.bundleID, path: identity.path, pid: .max)
        ]
        for target in mismatches {
            let result = await LayerAppWorkspace.requestActivation(target, fromForeground: false) { _, _ in
                XCTFail("Cannot activate a missing or replaced process")
                return app
            }
            XCTAssertFalse(result)
        }
    }

    func testReplacementDeclineAndCancellationNeverReportSuccessOrRetry() async throws {
        let (app, identity) = try process()
        var calls = 0
        let replaced = await LayerAppWorkspace.requestActivation(identity, fromForeground: false) { _, _ in
            calls += 1
            return NSRunningApplication.current
        }
        XCTAssertFalse(replaced)
        let declined = await LayerAppWorkspace.requestActivation(identity, fromForeground: false) { _, _ in
            calls += 1
            throw CocoaError(.userCancelled)
        }
        XCTAssertFalse(declined)
        let cancelled = await Task { @MainActor in
            await LayerAppWorkspace.requestActivation(identity, fromForeground: false) { _, _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return app
            }
        }.value
        XCTAssertFalse(cancelled)
        XCTAssertEqual(calls, 3)
    }
}
