/// All actions from one discovery share a source capturing the reviewed client.
/// Only the subset still authorized by the caller is eligible for a refresh.
@MainActor
public final class ActionActivitySource {
    fileprivate let refresh: @MainActor (Set<ActionReference>) async throws -> [ActionReference: ActionActivity]

    public init(_ refresh: @escaping @MainActor (Set<ActionReference>) async throws -> [ActionReference: ActionActivity]) {
        self.refresh = refresh
    }
}

public struct ActionActivity: Equatable, Sendable {
    public enum Phase: Sendable, Equatable {
        case running, waiting, done, failed, idle, unknown

        public var label: String {
            switch self {
            case .running: "Working"
            case .waiting: "Needs attention"
            case .done: "Done"
            case .failed: "Failed"
            case .idle: "Idle"
            case .unknown: "Status unavailable"
            }
        }
    }

    public let phase: Phase
    /// Selected within the owning session. This says nothing about whether
    /// its window is visible on this Mac.
    public let focused: Bool

    public init(phase: Phase, focused: Bool) {
        self.phase = phase
        self.focused = focused
    }

    /// Replace the previous sample entirely. Missing entries have no current
    /// evidence. A lost provider does not erase another provider's good read.
    @MainActor
    public static func read(_ actions: [AvailableAction]) async throws -> [ActionReference: Self] {
        try Task.checkCancellation()
        var sources: [ActionReference: ActionActivitySource] = [:]
        var ambiguous = Set<ActionReference>()
        for option in actions {
            guard let source = option.activitySource, option.choice.disabledReason == nil else { continue }
            if let existing = sources[option.id], existing !== source { ambiguous.insert(option.id) }
            sources[option.id] = source
        }
        for id in ambiguous { sources[id] = nil }
        let batches = Dictionary(grouping: sources, by: { ObjectIdentifier($0.value) })
        var sample: [ActionReference: Self] = [:]
        var failure: Error?
        for batch in batches.values {
            guard let source = batch.first?.value else { continue }
            let requested = Set(batch.map(\.key))
            do {
                let reply = try await source.refresh(requested)
                for (id, value) in reply where requested.contains(id) { sample[id] = value }
            } catch {
                failure = error
            }
            try Task.checkCancellation()
        }
        if sample.isEmpty, let failure { throw failure }
        return sample
    }
}
