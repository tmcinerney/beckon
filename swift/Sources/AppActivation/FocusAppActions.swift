import AppKit
import BeckonActions

/// Keep the reviewed running instance in memory. A PID alone can be reused.
/// Only the exact bundle ID and path belong in a local assignment.
@MainActor
protocol FocusableApplication: NSObjectProtocol {
    var processIdentifier: pid_t { get }
    var bundleIdentifier: String? { get }
    var bundleURL: URL? { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    var isTerminated: Bool { get }
    var isFinishedLaunching: Bool { get }
    func requestFocus() async throws -> Bool
}

extension NSRunningApplication: FocusableApplication {
    func requestFocus() async throws -> Bool {
        try Task.checkCancellation()
        guard !isTerminated, NSRunningApplication(processIdentifier: processIdentifier) == self else {
            return false
        }
        if NSApp?.isActive == true {
            if #available(macOS 14, *) { NSApp.yieldActivation(to: self) }
            return activate(options: [])
        }
        return try await RunningAppActivation.request(self) == .requested
    }
}

@MainActor
struct FocusAppWorkspace {
    let ownBundleID: String?
    let ownPID: pid_t
    let running: @MainActor () -> [any FocusableApplication]
    let frontmost: @MainActor () -> (any FocusableApplication)?
    let poll: @MainActor () async throws -> Void

    static let system = Self(ownBundleID: Bundle.main.bundleIdentifier, ownPID: getpid(),
                             running: { NSWorkspace.shared.runningApplications },
                             frontmost: { NSWorkspace.shared.frontmostApplication },
                             poll: { try await Task.sleep(for: .milliseconds(25)) })
}

@MainActor
package struct FocusAppActions: ActionProvider {
    package var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, failuresAreTargetSpecific: true)
    }
    nonisolated package static let actionID = ActionID(rawValue: "application.focus")!
    package let id = actionID
    package let name = "Focus running app"
    package let failuresAreTargetSpecific = true
    package let emptyMessage = "Open a single copy of the app you want to focus, then refresh."
    package let disclosure = """
        This brings the reviewed app forward. If it quits during a request, macOS may reopen it. \
        A replacement requires a new review.
        """

    private let workspace: FocusAppWorkspace

    package init() { self.init(workspace: .system) }
    init(workspace: FocusAppWorkspace) { self.workspace = workspace }

    package func title(for target: ActionReference) -> String? {
        Self.displayName(for: target, excluding: workspace.ownBundleID)
    }

    nonisolated package static func displayName(for target: ActionReference, excluding ownBundleID: String? = nil) -> String? {
        guard target.action == actionID, target.isValid, target.parameters.count == 2,
              let bundle = target.parameters["bundleID"], bundle != ownBundleID,
              bundle.wholeMatch(of: /[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*/) != nil,
              let path = target.parameters["path"], path.hasPrefix("/") else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let file = parts.last, file.lowercased().hasSuffix(".app") else { return nil }
        let name = file.dropLast(4).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return name.count > 48 ? String(name.prefix(47)) + "…" : name
    }

    func reference(for app: any FocusableApplication) -> ActionReference? {
        guard app.activationPolicy == .regular, app.isFinishedLaunching, !app.isTerminated,
              app.processIdentifier > 0, app.processIdentifier != workspace.ownPID,
              let bundle = app.bundleIdentifier, let url = app.bundleURL, url.isFileURL else { return nil }
        return ActionReference(action: id, parameters: ["bundleID": bundle, "path": url.path])
    }

    func candidates() -> [any FocusableApplication] {
        let regular = workspace.running().filter { !$0.isTerminated && $0.activationPolicy == .regular }
        let groups = Dictionary(grouping: regular) { $0.bundleIdentifier?.lowercased() }
        return groups.values.compactMap { $0.count == 1 ? $0.first : nil }
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        try Task.checkCancellation()
        let options = candidates().compactMap { app -> (title: String, action: AvailableAction)? in
            guard let target = reference(for: app), let title = title(for: target),
                  let bundle = app.bundleIdentifier, let path = target.parameters["path"] else { return nil }
            let pid = app.processIdentifier
            let action = AvailableAction(id: target, detail: bundle, state: "", help: "\(title)\n\(path)") {
                try await focus(app, pid: pid, target: target)
                return .focused
            }
            return (title, action)
        }
        return options.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.action.choice.detail < $1.action.choice.detail : order == .orderedAscending
        }.map(\.action)
    }

    private func focus(_ app: any FocusableApplication, pid: pid_t, target: ActionReference) async throws {
        func verifyIdentity() throws {
            guard app.processIdentifier == pid, reference(for: app) == target,
                  candidates().contains(where: { app.isEqual($0) && reference(for: $0) == target })
            else { throw Problem.changed }
        }
        try Task.checkCancellation()
        try verifyIdentity()
        if app.isEqual(workspace.frontmost()) { return }
        do {
            guard try await app.requestFocus() else { throw Problem.declined }
            for _ in 0..<24 {
                if app.isTerminated || app.isEqual(workspace.frontmost()) { break }
                try Task.checkCancellation()
                try await workspace.poll()
            }
        } catch is CancellationError {
            // Following this app can switch the pad during activation. Only a
            // positive readback of this same process can finish that tap.
            guard app.isEqual(workspace.frontmost()) else { throw CancellationError() }
        }
        try verifyIdentity()
        guard app.isEqual(workspace.frontmost()) else { throw Problem.declined }
    }

    private enum Problem: LocalizedError {
        case changed, declined

        var errorDescription: String? {
            switch self {
            case .changed: "The app closed or changed. Open one copy and review the binding again."
            case .declined: "Couldn’t confirm that the app came forward. Check its window and review the binding."
            }
        }
    }
}
