/// A rejected precondition can skip one attempt without withdrawing the
/// approval. This applies only to failures before submitting any output.
public protocol TransientActionError: Error {
    var transient: Bool { get }
}

public enum ActionTrigger: String, Codable, Sendable {
    case tap, hold
}

/// Acquired only after authorization. A release never consults discovery
/// again, even if permission to start new operations has been withdrawn.
public typealias ActionRelease = @MainActor @Sendable () throws -> Void

/// Safe to hand to the editor and to portable draft remapping. Choosing a
/// destination does not retain a live client or grant permission to run it.
public struct ActionChoice: Identifiable, Sendable {
    public let id: ActionReference
    /// A title for this discovery snapshot. The reference remains the saved identity.
    public let displayTitle: String?
    /// A local terminal identity for --here. The environment key isolates
    /// providers that happen to return the same handle. Never persisted.
    public let terminal: (variable: String, handle: String)?
    public let detail: String
    public let state: String
    public let help: String
    public let trigger: ActionTrigger
    public let disabledReason: String?
    public fileprivate(set) var instructions: HoldInstructions?

    public init(id: ActionReference, detail: String, state: String, help: String,
                 trigger: ActionTrigger = .tap, disabledReason: String? = nil, displayTitle: String? = nil,
                 terminal: (variable: String, handle: String)? = nil) {
        self.id = id
        self.displayTitle = displayTitle
        self.terminal = terminal
        self.detail = detail
        self.state = state
        self.help = help
        self.trigger = trigger
        self.disabledReason = disabledReason
    }
}

/// Providers capture the exact client and target discovered for a review.
public struct AvailableAction: Sendable {
    public enum Outcome: Sendable { case focused, selectedInBackground, completed, submitted }
    public fileprivate(set) var choice: ActionChoice
    public var id: ActionReference { choice.id }
    public enum Operation: Sendable {
        case tap(@MainActor @Sendable () async throws -> Outcome)
        case hold(@MainActor @Sendable () throws -> ActionRelease)
    }
    public let operation: Operation
    public let activitySource: ActionActivitySource?
    public let releaseReminder: String?

    public init(id: ActionReference, detail: String, state: String, help: String,
                 activitySource: ActionActivitySource? = nil, disabledReason: String? = nil,
                 displayTitle: String? = nil, terminal: (variable: String, handle: String)? = nil,
                 perform: @escaping @MainActor @Sendable () async throws -> Outcome) {
        choice = ActionChoice(id: id, detail: detail, state: state, help: help,
                              trigger: .tap, disabledReason: disabledReason, displayTitle: displayTitle,
                              terminal: terminal)
        self.activitySource = activitySource
        self.releaseReminder = nil
        operation = .tap(perform)
    }

    public init(id: ActionReference, detail: String, state: String, help: String,
                 disabledReason: String? = nil, releaseReminder: String? = nil,
                 displayTitle: String? = nil,
                 beginHold: @escaping @MainActor @Sendable () throws -> ActionRelease) {
        choice = ActionChoice(id: id, detail: detail, state: state, help: help,
                              trigger: .hold, disabledReason: disabledReason, displayTitle: displayTitle)
        activitySource = nil
        self.releaseReminder = releaseReminder
        operation = .hold(beginHold)
    }
}

@MainActor
public protocol ActionProvider: Sendable {
    var descriptor: ActionDescriptor { get }
    /// The local terminal environment key this provider can verify. Providers
    /// without one are never queried to identify the caller of --here.
    var terminalVariable: String? { get }

    /// Offline presentation only. Return nil for a target this provider cannot interpret.
    func title(for target: ActionReference) -> String?

    /// Browse the current choices and resolve any exact saved targets. No activation.
    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction]
}

public extension ActionProvider {
    var terminalVariable: String? { nil }
    var id: ActionID { descriptor.id }
    var name: String { descriptor.name }
    var trigger: ActionTrigger { descriptor.trigger }
    var disclosure: String { descriptor.disclosure }
    var emptyMessage: String { descriptor.emptyMessage }
    func discover() async throws -> [AvailableAction] { try await discover(for: []) }
}

public struct ActionGroup: Identifiable, Sendable {
    public let descriptor: ActionDescriptor
    public var id: ActionID { descriptor.id }
    public var name: String { descriptor.name }
    public var disclosure: String { descriptor.disclosure }
    public let options: [ActionChoice]
    public let emptyMessage: String

    public var availableAgents: [ActionChoice] {
        guard descriptor.isAgentTap else { return [] }
        return options.filter { $0.trigger == .tap && $0.disabledReason == nil }
    }
}

public struct ActionCatalog: Sendable {
    public fileprivate(set) var groups: [ActionGroup] = []
    public fileprivate(set) var operations: [ActionReference: AvailableAction] = [:]
}

/// Registration and discovery both fail closed on duplicate identifiers.
/// A broken provider may not suppress options supplied by an unrelated one.
@MainActor
public struct ActionLibrary {
    private struct Registration: Sendable {
        let id: ActionID
        let provider: any ActionProvider
    }

    private let registrations: [Registration]
    private let unavailableNames: [ActionID: String]

    public init(_ providers: [any ActionProvider], unavailableNames: [ActionID: String] = [:]) {
        self.unavailableNames = unavailableNames
        let registrations = providers.map { Registration(id: $0.id, provider: $0) }
        let counts = Dictionary(grouping: registrations, by: \.id)
        self.registrations = registrations.filter { counts[$0.id]?.count == 1 }
    }

    func provider(for target: ActionReference) -> (any ActionProvider)? {
        registrations.first { $0.id == target.action }?.provider
    }

    public var agentActions: Set<ActionID> { agentActions(forTerminal: nil) }

    public func agentActions(forTerminal variable: String?) -> Set<ActionID> {
        Set(registrations.compactMap { registration in
            let provider = registration.provider
            guard provider.descriptor.isAgentTap,
                  variable == nil || variable == provider.terminalVariable else { return nil }
            return registration.id
        })
    }

    public func failuresAreTargetSpecific(for target: ActionReference) -> Bool {
        provider(for: target)?.descriptor.failuresAreTargetSpecific ?? false
    }

    public func descriptor(for target: ActionReference) -> ActionDescriptor? {
        provider(for: target)?.descriptor
    }

    public func trigger(for target: ActionReference) -> ActionTrigger? {
        provider(for: target)?.trigger
    }

    public func title(for target: ActionReference) -> String {
        provider(for: target)?.title(for: target) ?? unavailableNames[target.action] ?? "Missing integration"
    }

    public func name(for target: ActionReference) -> String {
        provider(for: target)?.name ?? unavailableNames[target.action] ?? "Unavailable action"
    }

    public func discover(only requested: Set<ActionID>? = nil,
                          resolving targets: Set<ActionReference> = []) async throws -> ActionCatalog {
        try Task.checkCancellation()
        let selected = registrations.filter { requested?.contains($0.id) != false }
        guard !selected.isEmpty else { return ActionCatalog() }

        // Independent computers can be slow or offline. Bound concurrent
        // requests while keeping the picker in registration order.
        let results: [ActionID: Discovery]
        if let only = selected.first, selected.count == 1 {
            results = [only.id: try await Self.lookup(only, targets: targets)]
        } else {
            results = try await withThrowingTaskGroup(of: Discovery.self) { group in
                var completed = [ActionID: Discovery]()
                for (index, registration) in selected.enumerated() {
                    if index >= 4, let result = try await group.next() {
                        completed[result.id] = result
                    }
                    try Task.checkCancellation()
                    group.addTask { try await Self.lookup(registration, targets: targets) }
                }
                for try await result in group { completed[result.id] = result }
                return completed
            }
        }

        try Task.checkCancellation()
        var catalog = ActionCatalog()
        for entry in selected {
            guard entry.provider.id == entry.id, let result = results[entry.id] else { continue }
            for option in result.options where option.choice.disabledReason == nil {
                catalog.operations[option.id] = option
            }
            catalog.groups.append(ActionGroup(descriptor: entry.provider.descriptor,
                                              options: result.options.map(\.choice), emptyMessage: result.message))
        }
        return catalog
    }

    private struct Discovery: Sendable {
        let id: ActionID
        let options: [AvailableAction]
        let message: String
    }

    private static func lookup(_ registration: Registration, targets: Set<ActionReference>) async throws -> Discovery {
        try Task.checkCancellation()
        let provider = registration.provider
        let id = registration.id
        let options: [AvailableAction]
        let message: String
        do {
            let requestedTargets = targets.filter { $0.action == id }
            let agent = provider.descriptor.isAgentTap
            let matches = try await provider.discover(for: requestedTargets).filter {
                $0.id.action == id && $0.choice.trigger == provider.trigger &&
                    (agent ? $0.id.isValidAgentTarget : $0.id.isValid) && provider.title(for: $0.id) != nil
            }
            let references = Dictionary(grouping: matches, by: \.id)
            options = matches.filter { references[$0.id]?.count == 1 }.map { option in
                var prepared = option
                if prepared.choice.trigger == .hold {
                    prepared.choice.instructions = provider.descriptor.instructions(option.id)
                }
                return prepared
            }
            message = provider.emptyMessage
        } catch {
            options = []
            message = error.localizedDescription
        }
        try Task.checkCancellation()
        return Discovery(id: id, options: options, message: message)
    }
}
