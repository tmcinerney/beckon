import AppKit
import BeckonActions

@MainActor
package struct RemoteRexActions: ActionProvider {
    let computer: RexComputer
    var connect: @MainActor () throws -> RemoteRexConnection = { try .running() }

    package static func savedComputers() async -> [Integration] {
        guard let link = try? RemoteRexConnection.running(timeout: .milliseconds(400)),
              let directory = try? await link.local.directory(pid: link.pid),
              link.activation.stillRunning() else { return [] }
        return directory.computers.map { $0.integration }
    }

    package var descriptor: ActionDescriptor {
        .init(id: computer.id, name: "Rex · \(computer.name)",
              disclosure: "Selecting a pane on \(computer.name) changes focus for everyone viewing that session. Check the viewer name and ID. Beckon verifies the pane on the server and the local app in front, but cannot verify which window you see.",
              emptyMessage: "No agents reported status in sessions open to this Mac’s Rex viewer on \(computer.name).",
              role: .agent)
    }

    package func title(for target: ActionReference) -> String? {
        guard let pane = computer.target(target) else { return nil }
        return "\(pane.title) · \(computer.name)"
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        do {
            let link = try connect()
            let directory = try await link.local.directory(pid: link.pid)
            let remote = try link.route(to: computer, using: directory)
            let catalog = try await remote.discover(pid: link.pid)
            guard link.activation.stillRunning() else { throw RexProblem.clientChanged }
            let client = catalog.client
            let names = RexPaneNames(panes: catalog.panes)
            let viewer = "\(directory.viewer.label) (\(client.id.suffix(8)))"
            let activity = ActionActivitySource { references in
                let pins = references.compactMap { computer.target($0, viewer: client.id)?.reference }
                guard pins.count == references.count else { throw RexProblem.invalidResponse }
                try await link.check(computer, against: directory)
                let rows = try await remote.activity(for: Set(pins), in: client)
                guard link.activation.stillRunning() else { throw RexProblem.clientChanged }
                var sample = [ActionReference: ActionActivity]()
                for (pin, row) in rows { sample[computer.reference(pin, viewer: client.id)] = row }
                return sample
            }
            return catalog.panes.map { pane in
                let target = pane.target
                let name = names[pane]
                let detail = "\(computer.name) · \(name.detail) · Viewer \(viewer)"
                return AvailableAction(id: computer.reference(target.reference, viewer: client.id), detail: detail,
                                       state: ActionActivity.Phase(rexState: pane.state).label,
                                       help: "\(target.title) · \(detail) · \(client.id)",
                                       activitySource: activity, displayTitle: name.title) {
                    let selection = try await link.activation.select { operation in
                        try await link.check(computer, against: directory)
                        try await remote.perform(operation, target: target, client: client)
                    }
                    return selection == .frontmost ? .focused : .selectedInBackground
                }
            }
        } catch RexProblem.invalidResponse {
            throw RemoteUnavailable.connection(computer.name)
        } catch RexProblem.timeout {
            throw RemoteUnavailable.offline(computer.name)
        }
    }
}

private enum RemoteUnavailable: LocalizedError {
    case connection(String), offline(String)

    var errorDescription: String? {
        switch self {
        case .connection(let name):
            "Couldn’t verify Rex on \(name). Check its socket path, SSH host key and the SSH agent available to Beckon."
        case .offline(let name):
            "\(name) is offline or timed out. Check the SSH connection, then refresh."
        }
    }
}

extension RexComputer {
    var integration: Integration {
        let socket = usesLocalSocketPath ? " Requires the same Rex socket path as this Mac." : ""
        let trust = expectedHost == nil ? " First discovery trusts the saved SSH endpoint." : ""
        return Integration(id: id, revision: revision, name: "Rex · \(name)",
                           summary: "Use SSH and your local SSH agent to find agents on \(name). Pane focus is shared. Viewer names are self-reported.\(trust)\(socket)",
                           actions: [id]) { [RemoteRexActions(computer: self)] }
    }

    func reference(_ pin: ActionReference, viewer: String) -> ActionReference {
        var fields = pin.parameters
        fields["viewerID"] = viewer
        return ActionReference(action: id, parameters: fields)
    }

    func target(_ reference: ActionReference, viewer: String? = nil) -> RexTarget? {
        var fields = reference.parameters
        guard reference.action == id, let client = fields.removeValue(forKey: "viewerID"),
              RexTarget.validID(client, kind: "client"), viewer == nil || client == viewer,
              let target = RexTarget(ActionReference(action: RexTarget.actionID, parameters: fields)),
              target.isValid else { return nil }
        return target
    }
}
