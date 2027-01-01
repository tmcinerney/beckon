import AppKit
import BeckonActions
import XCTest
@testable import AppActivation

@MainActor
private final class ShortcutApp: NSObject, FocusableApplication {
    var processIdentifier: pid_t = 31
    var bundleIdentifier: String? = "test.writer"
    var bundleURL: URL? = URL(fileURLWithPath: "/Applications/Writer.app")
    var activationPolicy = NSApplication.ActivationPolicy.regular
    var isTerminated = false
    var isFinishedLaunching = true

    func requestFocus() async throws -> Bool {
        XCTFail("A shortcut may never activate an app")
        return false
    }
}

@MainActor
final class ShortcutActionsTests: XCTestCase {
    private let app = ActionReference(action: FocusAppActions.actionID,
                                      parameters: ["bundleID": "test.writer", "path": "/Applications/Writer.app"])
    private let writer = ShortcutApp()
    private lazy var apps = [writer]
    private lazy var front: ShortcutApp? = writer
    private lazy var current: ShortcutApp? = writer
    private var permission = true
    private var secure = false
    private var busy: CGKeyCode?
    private var beforeSubmit: () throws -> Void = {}
    private var afterDown: () -> Void = {}
    private var events = [String]()

    private var workspace: FocusAppWorkspace {
        FocusAppWorkspace(ownBundleID: "test.beckon", ownPID: 9, running: { self.apps },
                          frontmost: { self.front }, poll: { XCTFail("Unexpected poll") })
    }

    private var provider: ShortcutActions {
        let keyboard = ShortcutKeyboard(canPost: { self.permission }, process: { _ in self.current },
                                        secure: { self.secure },
                                        busy: { self.busy == $0 }, prepare: { chord in
            try self.beforeSubmit()
            return .init(down: { pid in
                self.events.append("down \(pid) \(chord.code) \(chord.flags.rawValue)")
                self.afterDown()
            }, up: { pid in self.events.append("up \(pid) \(chord.code) \(chord.flags.rawValue)") })
        })
        return ShortcutActions(workspace: workspace, keyboard: keyboard)
    }

    private func choice(_ key: UInt16 = 18, _ flags: NSEvent.ModifierFlags = .command) throws -> ActionChoice {
        try ShortcutActions.choice(for: app, keyCode: key, modifiers: flags)
    }

    private func reviewed() async throws -> @MainActor () async throws -> AvailableAction.Outcome {
        let target = try choice().id
        let catalog = try await ActionLibrary([provider]).discover(resolving: [target])
        guard case .tap(let run) = try XCTUnwrap(catalog.operations[target]).operation else {
            throw CancellationError()
        }
        return run
    }

    private let presetJSON = """
        {"version":1,"id":"preset.example.writer","name":"Writing tools","bundleID":"test.writer",
         "actions":[{"title":"Find","shortcut":"⌘F"},{"title":"New","shortcut":"⌘N"}]}
        """

    private func preset(_ json: String) throws -> PresetActions {
        try PresetActions(preset: .read(Data(json.utf8)), focus: .init(workspace: workspace), shortcuts: provider)
    }

    func testFileImportKeepsABoundedCopyAndRejectsSpecialFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("actions.json")
        try Data(presetJSON.utf8).write(to: file)
        let snapshot = try await ShortcutPreset.loadFile(file)
        let alias = root.appendingPathComponent("shortcut.json")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let pipe = root.appendingPathComponent("pipe.json")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        for invalid in [root, alias, pipe] {
            do {
                _ = try await ShortcutPreset.loadFile(invalid)
                XCTFail("Only a JSON file is supported")
            } catch ShortcutPreset.Problem.malformed {}
        }
        try Data(repeating: 0, count: ShortcutPreset.byteLimit + 1).write(to: file)
        do {
            _ = try await ShortcutPreset.loadFile(file)
            XCTFail("Oversize file accepted")
        } catch ShortcutPreset.Problem.tooLarge {}
        XCTAssertEqual(snapshot.actions.map(\.shortcut), ["⌘F", "⌘N"])
        XCTAssertTrue(events.isEmpty)
    }

    func testPresetUsesRealForegroundChecksAndNeverRebindsByRow() async throws {
        let actions = try preset(presetJSON)
        let library = ActionLibrary([actions])
        let catalog = try await library.discover()
        let choices = try XCTUnwrap(catalog.groups.first?.options)
        XCTAssertEqual(choices.map { library.title(for: $0.id) }, ["Find · Writer · ⌘F", "New · Writer · ⌘N"])
        let original = try XCTUnwrap(choices.first?.id)
        guard case .tap(let run) = catalog.operations[original]?.operation else { return XCTFail() }
        XCTAssertTrue(events.isEmpty)
        front = nil
        do { _ = try await run(); XCTFail() } catch { XCTAssertEqual(error as? ShortcutProblem, .background) }
        XCTAssertTrue(events.isEmpty)
        front = writer
        _ = try await run()
        XCTAssertEqual(events.count, 2)
        let changed = try preset(presetJSON.replacingOccurrences(of: "⌘F", with: "⌘P"))
        let newOptions = try await ActionLibrary([changed]).discover(resolving: [original])
        XCTAssertNil(newOptions.operations[original])
        writer.bundleURL = URL(fileURLWithPath: "/Other/Writer.app")
        let different = try await library.discover(resolving: [original])
        XCTAssertNil(different.operations[original])
        XCTAssertEqual(events.count, 2)
    }

    func testPresetNeedsExactlyOneRunningCopyAndPermission() async throws {
        let actions = try preset(presetJSON)
        let library = ActionLibrary([actions])
        permission = false
        let blocked = try await library.discover()
        XCTAssertEqual(blocked.groups.first?.options.count, 2)
        XCTAssertTrue(blocked.operations.isEmpty)
        permission = true
        apps.append(ShortcutApp())
        let ambiguous = try await library.discover()
        XCTAssertTrue(ambiguous.groups[0].options.isEmpty)
        apps.removeAll()
        let missing = try await library.discover()
        XCTAssertTrue(missing.operations.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testPresetRejectsUnrecognizedFieldsInvalidNamesAndDisallowedShortcuts() throws {
        for (key, value) in [("⌘N", "⌘F"), ("⌘N", "⌘Q"), ("⌘N", "⌘W"), ("Find", "New"),
                             ("Find", "Line\\nBreak"), ("Find", " B"), ("⌘N", "N"), ("test.writer", "/App"),
                             ("preset.example.writer", "application.focus"), ("version\":1", "version\":2"),
                             ("\"title\":\"New\"", "\"title\":\"New\",\"script\":\"sample\""),
                             ("\"actions\":", "\"path\":\"/App\",\"actions\":")] {
            XCTAssertThrowsError(try preset(presetJSON.replacingOccurrences(of: key, with: value)), value)
        }
        XCTAssertThrowsError(try ShortcutPreset.read(Data(repeating: 10, count: ShortcutPreset.byteLimit + 1)))
        XCTAssertTrue(events.isEmpty)
    }

    func testRecorderAndSavedShortcutUseTheSameAllowlist() async throws {
        XCTAssertEqual(ShortcutChord.allowed.count, 34 * 8)
        for chord in ShortcutChord.allowed.values {
            let flags = NSEvent.ModifierFlags(rawValue: UInt(chord.flags.rawValue))
            let item = try choice(chord.code, flags)
            XCTAssertEqual(item.detail, chord.label)
            XCTAssertEqual(ShortcutActions.app(for: item.id), app)
            XCTAssertEqual(provider.title(for: item.id), "Writer · " + chord.label)
            XCTAssertEqual(item.trigger, .tap)
        }
        XCTAssertEqual(try choice(18).detail, "⌘1")
        XCTAssertEqual(try choice(19).detail, "⌘2")
        XCTAssertEqual(try choice(2, [.option, .command]).detail, "⌥⌘D")
        XCTAssertEqual(try choice(2, [.command, .shift, .option, .control]).detail, "⌃⌥⇧⌘D")
        for key: UInt16 in [12, 13, 36, 48, 49, 51, 53, 76, 122, .max] {
            XCTAssertThrowsError(try choice(key, [.control, .command]))
        }
        for flags: NSEvent.ModifierFlags in [[], .shift, .control, .option, [.command, .function],
                                              [.command, .numericPad], [.command, .capsLock]] {
            XCTAssertThrowsError(try choice(18, flags))
        }
        XCTAssertThrowsError(try ShortcutActions.choice(for: choice().id, keyCode: 18, modifiers: .command))
    }

    func testDiscoversOnlyRequestedCanonicalTargetsInRunningApps() async throws {
        let items = try await provider.discover()
        XCTAssertTrue(items.isEmpty)
        let valid = try choice().id
        var invalid = [app]
        for change in [["shortcut": "⌘Q"], ["shortcut": "⌘W"], ["shortcut": "⌘↩"], ["shortcut": "⌘⌥D"],
                       ["shortcut": "⌘K"], ["shortcut": "⌘1\n"], ["shortcut": "18"], ["shortcut": "text"],
                       ["path": "relative.app"], ["command": "ignored"], ["bundleID": "test.beckon"]] {
            let fields = valid.parameters.merging(change) { _, new in new }
            invalid.append(ActionReference(action: provider.id, parameters: fields))
        }
        for target in invalid { XCTAssertNil(provider.title(for: target)) }
        let library = ActionLibrary([provider])
        let catalog = try await library.discover(resolving: Set(invalid + [valid]))
        XCTAssertEqual(Array(catalog.operations.keys), [valid])
        let duplicate = ShortcutApp()
        duplicate.processIdentifier = 32
        apps.append(duplicate)
        let ambiguous = try await provider.discover(for: [valid])
        XCTAssertTrue(ambiguous.isEmpty)
        apps = []
        let closed = try await provider.discover(for: [valid])
        XCTAssertTrue(closed.isEmpty)
        XCTAssertEqual(provider.title(for: valid), "Writer · ⌘1")
        XCTAssertTrue(events.isEmpty)
    }

    func testOnlyTheReviewedPIDReceivesBothEdgesEvenIfFocusMovesAfterDown() async throws {
        let run = try await reviewed()
        afterDown = { [weak self] in
            self?.front = nil
            self?.permission = false
            self?.writer.processIdentifier = 47
        }
        guard case .submitted = try await run() else { return XCTFail("Expected submission only") }
        XCTAssertEqual(events, ["down 31 18 1048576", "up 31 18 1048576"])
    }

    func testTemporaryFailuresSkipOnlyOneAttempt() async throws {
        front = nil
        let run = try await reviewed()
        for problem in [ShortcutProblem.background, .secure, .busy] {
            do { _ = try await run(); XCTFail("Expected \(problem)") }
            catch let failure as ShortcutProblem {
                XCTAssertEqual(failure, problem)
                XCTAssertTrue(failure.transient)
            }
            front = writer
            secure = problem == .background
            busy = problem == .secure ? 18 : nil
        }
        XCTAssertTrue(events.isEmpty)
        _ = try await run()
        XCTAssertEqual(events.count, 2)
    }

    func testPermissionRevocationBlocksSubmissionAndNewReviews() async throws {
        let run = try await reviewed()
        permission = false
        do { _ = try await run(); XCTFail("Expected permission failure") }
        catch let error as ShortcutProblem { XCTAssertEqual(error, .permission) }
        let target = try choice().id
        let catalog = try await ActionLibrary([provider]).discover(resolving: [target])
        XCTAssertNotNil(catalog.groups.first?.options.first?.disabledReason)
        XCTAssertTrue(catalog.operations.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testReplacementWithReusedPIDAndChangesBeforeFirstPostAreRejected() async throws {
        let run = try await reviewed()
        let cancelled = Task { @MainActor in try await run() }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Submitted after cancellation") } catch is CancellationError {}
        beforeSubmit = { [weak self] in self?.front = nil }
        do { _ = try await run(); XCTFail("Expected lost focus") }
        catch let error as ShortcutProblem { XCTAssertEqual(error, .background) }
        beforeSubmit = { throw ShortcutProblem.creation }
        do { _ = try await run(); XCTFail("Expected preparation failure") }
        catch let error as ShortcutProblem { XCTAssertEqual(error, .creation) }
        beforeSubmit = {}
        current = ShortcutApp()
        front = writer
        do { _ = try await run(); XCTFail("Accepted a reused PID despite a stale app list") }
        catch let error as ShortcutProblem { XCTAssertEqual(error, .changed) }
        current = writer
        for mutate in [
            { self.writer.processIdentifier = 42 },
            { self.writer.bundleURL = URL(fileURLWithPath: "/Moved/Writer.app") },
            { self.writer.bundleIdentifier = "test.other" },
            { self.apps = [ShortcutApp()]; self.front = self.apps.first }
        ] {
            let saved = (writer.processIdentifier, writer.bundleURL, writer.bundleIdentifier)
            front = writer
            mutate()
            do { _ = try await run(); XCTFail("Expected stale identity") }
            catch let error as ShortcutProblem {
                XCTAssertEqual(error, .changed)
                XCTAssertFalse(error.transient)
            }
            (writer.processIdentifier, writer.bundleURL, writer.bundleIdentifier) = saved
        }
        XCTAssertTrue(events.isEmpty)
    }
}
