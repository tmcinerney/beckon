import AppKit
import AppActivation
import XCTest
@testable import RexFocus

@MainActor
private final class ActivationFixture {
    var running = true
    var frontmost = false
    var activations = 0
    var waits = 0
    var requests: [RexAPI.Operation] = []
    var onActivation: () throws -> Void = {}
    var onWait: () throws -> Void = {}
    var onRequest: (RexAPI.Operation) throws -> Void = { _ in }

    func perform() async throws -> RexSelection {
        let subject = RexActivation(
            stillRunning: { self.running },
            isFrontmost: { self.frontmost },
            requestActivation: { self.activations += 1; try self.onActivation() },
            pollLimit: 3,
            waitForActivation: { self.waits += 1; try self.onWait() }
        )
        return try await subject.select { operation in
            self.requests.append(operation)
            try self.onRequest(operation)
        }
    }
}

@MainActor
final class RexActivationTests: XCTestCase {
    func testForegroundAppReceivesExactlyOneRequestAndNoReopen() async throws {
        let fixture = ActivationFixture()
        fixture.frontmost = true
        let result = try await fixture.perform()
        XCTAssertEqual(result, .frontmost)
        XCTAssertEqual(fixture.requests, [.focus])
        XCTAssertEqual(fixture.activations, 0)
        XCTAssertEqual(fixture.waits, 0)
    }

    func testDelayedActivationConfirmsPaneWithoutReplayingFocus() async throws {
        let fixture = ActivationFixture()
        fixture.onWait = { [unowned fixture] in fixture.frontmost = fixture.waits == 2 }
        let result = try await fixture.perform()
        XCTAssertEqual(result, .frontmost)
        XCTAssertEqual(fixture.activations, 1)
        XCTAssertEqual(fixture.waits, 2)
        XCTAssertEqual(fixture.requests, [.focus, .verify])
    }

    func testNoActivationIsReportedAsBackgroundIfPaneStillMatches() async throws {
        let fixture = ActivationFixture()
        let result = try await fixture.perform()
        XCTAssertEqual(result, .inBackground)
        XCTAssertEqual(fixture.activations, 1)
        XCTAssertEqual(fixture.waits, 3)
        XCTAssertEqual(fixture.requests, [.focus, .verify])
    }

    func testStaleTargetAndEarlyFailureDoNotRaiseRex() async throws {
        for missing in [false, true] {
            let fixture = ActivationFixture()
            fixture.running = !missing
            fixture.onRequest = { _ in throw RexProblem.missing }
            do { _ = try await fixture.perform(); XCTFail("Unexpected success") }
            catch { XCTAssertEqual(error as? RexProblem, missing ? .clientChanged : .missing) }
            XCTAssertEqual(fixture.activations, 0)
            XCTAssertEqual(fixture.requests, missing ? [] : [.focus])
        }
    }

    func testNoSecondRequestOnExitOrCancellation() async throws {
        for cancelled in [false, true] {
            let fixture = ActivationFixture()
            fixture.onActivation = { [unowned fixture] in
                if cancelled { throw CancellationError() }
                fixture.running = false
            }
            do { _ = try await fixture.perform(); XCTFail("Unexpected success") }
            catch is CancellationError { XCTAssertTrue(cancelled) }
            catch { XCTAssertEqual(error as? RexProblem, .clientChanged) }
            XCTAssertEqual(fixture.activations, 1)
            XCTAssertEqual(fixture.requests, [.focus])
        }
    }

    func testAnotherPaneWinningDuringActivationDoesNotReportSuccessOrRetry() async throws {
        let fixture = ActivationFixture()
        fixture.onActivation = { [unowned fixture] in fixture.frontmost = true }
        fixture.onRequest = { if $0 == .verify { throw RexProblem.unverified } }
        do { _ = try await fixture.perform(); XCTFail("Unexpected success") }
        catch { XCTAssertEqual(error as? RexProblem, .unverified) }
        XCTAssertEqual(fixture.requests, [.focus, .verify])
        XCTAssertEqual(fixture.activations, 1)
    }

    func testWorkspaceMustReturnTheOriginalRunningInstance() async throws {
        // Use real AppKit process identities for the comparison only.
        // All three open closures are fakes. No app receives an activation event.
        guard let instance = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
              let url = instance.bundleURL else { throw XCTSkip("Needs a Mac desktop process identity.") }
        let replacement = NSRunningApplication.current
        XCTAssertNotEqual(instance, replacement)
        var urls = [URL]()
        let correct = RexActivation(instance) { requested, configuration in
            urls.append(requested)
            XCTAssertTrue(configuration.activates)
            XCTAssertFalse(configuration.createsNewApplicationInstance)
            return instance
        }
        XCTAssertTrue(correct.stillRunning())
        try await correct.requestActivation()
        let mismatched = RexActivation(instance) { requested, _ in
            urls.append(requested)
            return replacement
        }
        do {
            try await mismatched.requestActivation()
            XCTFail("Reused a different process")
        } catch {
            XCTAssertEqual(error as? RexProblem, .clientChanged)
        }
        let declined = RexActivation(instance) { requested, _ in
            urls.append(requested)
            throw CocoaError(.userCancelled)
        }
        try await declined.requestActivation()
        XCTAssertEqual(urls, [url, url, url])
    }

    func testConfigurationTargetsTheRunningCopyWithoutPromptsOrRecentItems() {
        let options = RunningAppActivation.configuration()
        XCTAssertTrue(options.activates)
        XCTAssertFalse(options.createsNewApplicationInstance)
        XCTAssertFalse(options.allowsRunningApplicationSubstitution)
        XCTAssertFalse(options.promptsUserIfNeeded)
        XCTAssertFalse(options.addsToRecentItems)
        XCTAssertFalse(options.hidesOthers)
    }
}
