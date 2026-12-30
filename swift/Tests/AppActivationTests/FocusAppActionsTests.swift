import AppKit
import BeckonActions
import XCTest
@testable import AppActivation

@MainActor
private final class FakeApp: NSObject, FocusableApplication {
    var processIdentifier: pid_t
    var bundleIdentifier: String?
    var bundleURL: URL?
    var activationPolicy = NSApplication.ActivationPolicy.regular
    var isTerminated = false
    var isFinishedLaunching = true
    var requests = 0
    var activate: () -> Bool = { true }

    init(_ title: String = "Editor", pid: pid_t = 22) {
        processIdentifier = pid
        bundleIdentifier = "test." + title.lowercased()
        bundleURL = URL(fileURLWithPath: "/Applications/\(title).app")
    }

    func requestFocus() async throws -> Bool {
        requests += 1
        return activate()
    }
}

@MainActor
final class FocusAppActionsTests: XCTestCase {
    private var apps = [FakeApp]()
    private var front: FakeApp?
    private var polls = 0
    private var tick: () -> Void = {}

    private var provider: FocusAppActions {
        FocusAppActions(workspace: FocusAppWorkspace(
            ownBundleID: "test.beckon", ownPID: 11,
            running: { self.apps }, frontmost: { self.front }, poll: {
                self.polls += 1
                self.tick()
            }))
    }

    private func reviewed(_ app: FakeApp) async throws -> @MainActor () async throws -> AvailableAction.Outcome {
        apps = [app]
        let catalog = try await ActionLibrary([provider]).discover()
        XCTAssertEqual(catalog.operations.count, 1)
        guard case .tap(let run) = try XCTUnwrap(catalog.operations.values.first).operation else {
            throw CancellationError()
        }
        return run
    }

    func testOnlyRegularUniqueIdentifiedAppsAreOffered() async throws {
        let helper = FakeApp("Helper", pid: 1)
        helper.activationPolicy = .accessory
        let closed = FakeApp("Closed", pid: 2)
        closed.isTerminated = true
        let starting = FakeApp("Starting", pid: 3)
        starting.isFinishedLaunching = false
        let moved = FakeApp("Duplicate", pid: 4)
        moved.bundleURL = URL(fileURLWithPath: "/Other/Duplicate.app")
        let unidentified = FakeApp("NoID", pid: 5)
        unidentified.bundleIdentifier = nil
        let noURL = FakeApp("NoURL", pid: 6)
        noURL.bundleURL = nil
        let web = FakeApp("Web", pid: 7)
        web.bundleURL = URL(string: "https://example.invalid/Web.app")
        apps = [helper, closed, starting, moved, FakeApp("Duplicate", pid: 8), unidentified, noURL, web,
                FakeApp("Beckon", pid: 9), FakeApp("Self", pid: 11), FakeApp("Invalid", pid: -1),
                FakeApp("Writer", pid: 12), FakeApp("Editor")]
        let actions = try await provider.discover()
        XCTAssertEqual(actions.compactMap { provider.title(for: $0.id) }, ["Editor", "Writer"])
        XCTAssertTrue(apps.allSatisfy { $0.requests == 0 })
        let id = try XCTUnwrap(actions.first?.id)
        XCTAssertEqual(id.parameters, ["bundleID": "test.editor", "path": "/Applications/Editor.app"])
        let reopened = try JSONDecoder().decode(ActionReference.self, from: JSONEncoder().encode(id))
        apps = []
        XCTAssertEqual(provider.title(for: reopened), "Editor")
        let catalog = try await ActionLibrary([provider]).discover()
        XCTAssertNil(catalog.operations[reopened])
    }

    func testMalformedSavedTargetsHaveNoTitleOrExecutable() async throws {
        apps = [FakeApp()]
        let catalog = try await ActionLibrary([provider]).discover()
        for fields in [
            ["bundleID": "test.editor", "path": "Editor.app"],
            ["bundleID": "test.editor", "path": "/Applications/../Editor.app"],
            ["bundleID": "test.editor", "path": "/Applications/.app"],
            ["bundleID": "test.editor", "path": "/Applications/Editor"],
            ["bundleID": "test.editor", "path": "/Applications/Editor.app", "args": "ignored"],
            ["bundleID": "test.beckon", "path": "/Applications/Beckon.app"],
            ["bundleID": "", "path": "/Applications/Editor.app"],
            ["bundleID": "bad/value", "path": "/Applications/Editor.app"]
        ] {
            let pin = ActionReference(action: provider.id, parameters: fields)
            XCTAssertNil(provider.title(for: pin))
            XCTAssertNil(catalog.operations[pin])
        }
    }

    func testFreshReviewCanUseRestartedAppButStalePinsCannot() async throws {
        let changes: [(FakeApp) -> Void] = [
            { $0.isTerminated = true },
            { $0.activationPolicy = .accessory },
            { $0.isFinishedLaunching = false },
            { $0.bundleIdentifier = "test.other" },
            { $0.bundleURL = URL(fileURLWithPath: "/Moved/Editor.app") },
            { $0.processIdentifier = 23 },
            { _ in self.apps.removeAll() },
            { _ in self.apps.append(FakeApp(pid: 23)) },
            { _ in self.apps = [FakeApp(pid: 23)] },
            { _ in self.apps = [FakeApp(pid: 22)] }
        ]
        for change in changes {
            let app = FakeApp()
            let run = try await reviewed(app)
            change(app)
            do { _ = try await run(); XCTFail("Accepted a stale review") }
            catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
            XCTAssertEqual(app.requests, 0)
            XCTAssertTrue(apps.allSatisfy { $0.requests == 0 })
        }
        let replacement = FakeApp(pid: 23)
        let run = try await reviewed(replacement)
        front = replacement
        guard case .focused = try await run() else { return XCTFail("Expected foreground") }
        XCTAssertEqual(replacement.requests, 0)
    }

    func testOneRequestRequiresPositiveForegroundReadback() async throws {
        let app = FakeApp()
        let run = try await reviewed(app)
        tick = { [weak self] in self?.front = app }
        guard case .focused = try await run() else { return XCTFail("Expected foreground") }
        XCTAssertEqual(app.requests, 1)
        XCTAssertEqual(polls, 1)
        tick = {}
        front = nil
        do { _ = try await run(); XCTFail("Accepted background app") } catch {}
        XCTAssertEqual(polls, 25)
        XCTAssertEqual(app.requests, 2)
        app.activate = { false }
        do { _ = try await run(); XCTFail("Accepted refusal") } catch {}
        XCTAssertEqual(app.requests, 3)
        XCTAssertEqual(polls, 25)
    }

    func testFollowCancellationCanConcludeOnlyAfterVerifyingTheOriginalAppInFront() async throws {
        let app = FakeApp()
        let run = try await reviewed(app)
        app.activate = { [weak self, weak app] in
            self?.front = app
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let job = Task { @MainActor in try await run() }
        let outcome = try await job.value
        guard case .focused = outcome else { return XCTFail("Missing confirmed focus") }
        XCTAssertEqual(app.requests, 1)
    }

    func testReplacementDuringRequestAndCancellationFailClosed() async throws {
        let app = FakeApp()
        let run = try await reviewed(app)
        let cancelled = Task { @MainActor in try await run() }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Accepted cancellation") } catch is CancellationError {}
        XCTAssertEqual(app.requests, 0)
        let replacement = FakeApp()
        app.activate = { [weak self, weak app] in
            app?.isTerminated = true
            self?.apps = [replacement]
            self?.front = replacement
            return true
        }
        do { _ = try await run(); XCTFail("Accepted replacement") } catch {}
        XCTAssertEqual(app.requests, 1)
        XCTAssertEqual(replacement.requests, 0)
    }
}
