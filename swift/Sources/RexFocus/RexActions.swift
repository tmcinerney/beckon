import BeckonActions

@MainActor
package struct RexActions: ActionProvider {
    package static let integration = Integration(
        id: ActionID(rawValue: "app.rex")!, name: "Rex",
        summary: "Find local agents, focus a pane and show its status on a key.",
        actions: [RexTarget.actionID]
    ) { [RexActions()] }

    package var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, role: .agent)
    }
    private let client: any RexControlling
    private static let variable = "REX_BLOCK"
    package var terminalVariable: String? { Self.variable }
    package let id = RexTarget.actionID
    package let name = "Focus in Rex"
    package let disclosure = "This brings Rex forward and selects the pane for everyone viewing that session."
    package let emptyMessage = "No local Rex agents reported a status. Start an agent in Rex, then refresh."

    package init(_ client: any RexControlling = LocalRex()) { self.client = client }

    package func title(for target: ActionReference) -> String? { RexTarget(target)?.title }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        let catalog = try await client.discover()
        let verified = catalog.client
        let activity = try (client as? any RexActivityReading)?.activitySource(for: verified)
        let names = RexPaneNames(panes: catalog.panes)
        return catalog.panes.map { pane in
            let target = pane.target
            let name = names[pane]
            return AvailableAction(id: target.reference, detail: name.detail,
                                   state: ActionActivity.Phase(rexState: pane.state).label,
                                   help: "\(target.title) · \(name.detail)",
                                   activitySource: activity, displayTitle: name.title,
                                   terminal: (Self.variable, target.blockID)) { [client] in
                switch try await client.focus(target, in: verified) {
                case .frontmost: .focused
                case .inBackground: .selectedInBackground
                }
            }
        }
    }
}
