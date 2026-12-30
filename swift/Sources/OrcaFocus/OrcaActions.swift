import BeckonActions

@MainActor
package struct OrcaActions: ActionProvider {
    package static let integration = Integration(
        id: ActionID(rawValue: "app.orca")!, name: "Orca",
        summary: "Find local Orca agents and switch to a live terminal.",
        actions: [OrcaTarget.actionID]
    ) { [OrcaActions()] }

    package let descriptor = ActionDescriptor(
        id: OrcaTarget.actionID, name: "Focus in Orca",
        disclosure: """
            Asks Orca to show the pinned agent’s terminal, then asks macOS to bring Orca forward. \
            If Orca quits during activation, macOS may reopen it.
            """,
        emptyMessage: "No local Orca agents were found. Open an agent in Orca, then refresh.",
        role: .agent
    )

    private let backend: OrcaBackend
    private static let variable = "ORCA_TERMINAL_HANDLE"
    package var terminalVariable: String? { Self.variable }

    package init() { backend = .system }

    init(backend: OrcaBackend) { self.backend = backend }

    package func title(for target: ActionReference) -> String? {
        OrcaTarget(target)?.surface.title
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        let app = try backend.running()
        try app.checkRunning()
        let catalog = try await app.api.discover(pid: app.pid)
        try app.checkRunning()
        let reviewed = Dictionary(uniqueKeysWithValues: catalog.agents.map { ($0.target.reference, $0) })
        let activity = ActionActivitySource { authorized in
            try app.checkRunning()
            let updated = try await app.api.discover(pid: app.pid)
            try app.checkRunning()
            guard catalog.runtime == updated.runtime else { throw OrcaProblem.restarted }
            return Dictionary(uniqueKeysWithValues: updated.agents.compactMap { agent in
                let id = agent.target.reference
                guard authorized.contains(id), let original = reviewed[id],
                      agent.matchesTerminal(original) else { return nil }
                // The agent list reports activity, independently of any window’s selection.
                return (id, ActionActivity(phase: agent.phase, focused: false))
            })
        }
        return catalog.agents.map { agent in
            let state = agent.target.surface == .chat ? "Open in Orca" : agent.phase.label
            return AvailableAction(id: agent.target.reference, detail: agent.detail, state: state,
                                   help: agent.detail, activitySource: agent.terminal == nil ? nil : activity,
                                   disabledReason: agent.disabledReason, displayTitle: agent.title,
                                   terminal: agent.terminal.map { (Self.variable, $0.handle) }) {
                try await app.select(agent, runtime: catalog.runtime)
            }
        }
    }
}
