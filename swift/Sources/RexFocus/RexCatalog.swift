import Foundation
import BeckonActions

package struct RexPane: Hashable, Decodable, Identifiable, Sendable {
    package var id: RexTarget { target }
    package let target: RexTarget
    package let session: String
    package let window: String
    package let label: String?
    package let programTitle: String?
    package let terminalTitle: String?
    package let state: String
    package let focused: Bool

    package init(target: RexTarget, session: String, window: String, state: String, focused: Bool,
                 label: String? = nil, programTitle: String? = nil, terminalTitle: String? = nil) {
        self.target = target
        self.session = session
        self.window = window
        self.label = label
        self.programTitle = programTitle
        self.terminalTitle = terminalTitle
        self.state = state
        self.focused = focused
    }
}

package struct RexClient: Equatable, Sendable {
    package let id: String
    package let pid: Int32
    package init(id: String, pid: Int32) { self.id = id; self.pid = pid }
}

package struct RexCatalog: Equatable, Sendable {
    package let client: RexClient
    package let panes: [RexPane]

    package init(client: RexClient, panes: [RexPane]) {
        self.client = client
        self.panes = panes
    }
}

/// Both outcomes require a positive pane readback from Rex.
package enum RexSelection: Equatable, Sendable {
    case frontmost, inBackground
}

@MainActor
package protocol RexControlling {
    func discover() async throws -> RexCatalog
    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection
}

package enum RexProblem: LocalizedError, Equatable, TargetSpecificActionError {
    case unavailable, clientChanged, unsupported, missing, refused(String), unverified, timeout, invalidResponse

    package var isTargetSpecific: Bool { self == .missing }

    package var errorDescription: String? {
        switch self {
        case .unavailable: "Open Rex on this Mac and try again."
        case .clientChanged: "Rex reconnected or this Mac’s window is ambiguous. Review the bindings again."
        case .unsupported: "This Rex client doesn’t offer Go to Session."
        case .missing: "The pinned agent is no longer in that pane. Choose a new target."
        case .refused(let reason): "Rex declined the switch. \(reason)"
        case .unverified: "Rex didn’t confirm the pane. Check its window before trying again."
        case .timeout: "Rex timed out. Check its window before trying again."
        case .invalidResponse: "Couldn’t verify the reply from Rex. Refresh the agent list."
        }
    }
}
