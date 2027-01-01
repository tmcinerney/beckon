import BeckonActions
import Foundation

enum OrcaProblem: LocalizedError, Equatable, TargetSpecificActionError {
    case unavailable, restarted, invalidResponse, missing, nativeChat, unverified, timeout

    var isTargetSpecific: Bool { self == .missing || self == .nativeChat }

    var errorDescription: String? {
        switch self {
        case .unavailable: "Open Orca on this Mac and refresh the agent list."
        case .restarted: "Orca reconnected. Refresh the agent list and try again."
        case .invalidResponse: "Couldn’t verify Orca’s reply. Check that your local Orca is up to date."
        case .missing: "The pinned agent is no longer in that Orca terminal. Refresh the agent list."
        case .nativeChat: "Open this native chat in Orca. Beckon needs Orca to confirm the exact tab it selected."
        case .unverified: "Orca didn’t confirm the switch. Check the Orca window before trying again."
        case .timeout: "Orca timed out. Check the Orca window before trying again."
        }
    }
}

struct OrcaTerminal: Decodable, Equatable, Sendable {
    let handle: String
    let incarnationId: String?
    let worktreeId: String
    let tabId: String
    let leafId: String?
    let executionHostId: String
    let connected: Bool
    let orphaned: Bool?
    let verdict: String?

    var pane: String? {
        guard executionHostId == "local", OrcaTarget.token(tabId),
              let leafId, OrcaTarget.uuid(leafId) else { return nil }
        return "\(tabId):\(leafId)"
    }

    var isLive: Bool {
        connected && orphaned != true && verdict == "live" && handle.hasPrefix("term_") &&
            handle.utf8.count > 5 && OrcaTarget.token(handle) && incarnationId.map(OrcaTarget.token) == true
    }
}

struct OrcaAgent: Sendable {
    let target: OrcaTarget
    let worktreeId: String
    let title: String
    let detail: String
    let phase: ActionActivity.Phase
    let terminal: OrcaTerminal?
    let disabledReason: String?

    func matchesTerminal(_ reviewed: OrcaAgent) -> Bool {
        target == reviewed.target && worktreeId.utf8.elementsEqual(reviewed.worktreeId.utf8) &&
            terminal != nil && terminal == reviewed.terminal
    }
}

struct OrcaCatalog: Sendable {
    let runtime: String
    let agents: [OrcaAgent]
}

struct OrcaAPI: Sendable {
    private struct Envelope<Payload: Decodable>: Decodable {
        struct Metadata: Decodable { let runtimeId: String }
        let ok: Bool
        let result: Payload
        let _meta: Metadata
    }

    private struct Status: Decodable {
        struct App: Decodable { let running: Bool; let pid: Int32? }
        struct Runtime: Decodable { let reachable: Bool; let runtimeId: String }
        struct Target: Decodable { let kind: String }
        let app: App
        let runtime: Runtime
        let target: Target
    }

    private struct HostScope: Decodable { let hostIds: [String] }

    private struct AgentList: Decodable {
        struct Row: Decodable {
            let kind: String
            let orcaSessionId: String?
            let paneKey: String?
            let worktreeId: String?
            let hostId: String?
            let agent: String?
            let title: String?
            let repo: String?
            let workspace: String?
            let state: String?
            let mainAgentState: String?

            var target: OrcaTarget? {
                guard hostId == "local", let orcaSessionId, let paneKey,
                      let surface = OrcaTarget.Surface(rawValue: kind) else { return nil }
                return OrcaTarget(surface: surface, session: orcaSessionId, pane: paneKey)
            }

            var phase: ActionActivity.Phase {
                switch state ?? mainAgentState {
                case "working": .running
                case "waiting", "blocked": .waiting
                case "done": .done
                default: .unknown
                }
            }

            var displayTitle: String {
                OrcaTarget.label(title) ?? OrcaTarget.label(agent)?.capitalized ?? "Orca agent"
            }

            var workspaceDetail: [String] {
                [OrcaTarget.label(repo), OrcaTarget.label(workspace)].compactMap { $0 }
            }
        }
        let agents: [Row]
        let hostScope: HostScope
        let truncated: Bool?
    }

    private struct TerminalList: Decodable {
        let terminals: [OrcaTerminal]
        let hostScope: HostScope
        let truncated: Bool?
    }

    private struct Switch: Decodable {
        struct Focus: Decodable {
            let handle: String
            let tabId: String?
            let worktreeId: String?
            let navigated: Bool
        }
        let focus: Focus
    }

    let run: @Sendable ([String]) async throws -> Data

    func discover(pid: Int32) async throws -> OrcaCatalog {
        let status = try await call(["status"], as: Status.self)
        guard status.result.target.kind == "local", status.result.app.running, status.result.runtime.reachable
        else { throw OrcaProblem.unavailable }
        let runtime = status._meta.runtimeId
        guard status.result.app.pid == pid, status.result.runtime.runtimeId == runtime
        else { throw OrcaProblem.restarted }

        async let agents = call(["agent", "list"], as: AgentList.self)
        async let terminals = call(["terminal", "list", "--limit", "512"], as: TerminalList.self)
        let (agentReply, terminalReply) = try await (agents, terminals)
        guard agentReply._meta.runtimeId == runtime, terminalReply._meta.runtimeId == runtime
        else { throw OrcaProblem.restarted }
        let agentList = agentReply.result
        let terminalList = terminalReply.result
        guard agentList.hostScope.hostIds == ["local"], terminalList.hostScope.hostIds == ["local"]
        else { throw OrcaProblem.invalidResponse }
        return OrcaCatalog(runtime: runtime, agents: localAgents(agentList, in: terminalList))
    }

    func select(_ terminal: OrcaTerminal, runtime: String) async throws {
        guard terminal.isLive, terminal.pane != nil, OrcaTarget.uuid(runtime) else { throw OrcaProblem.missing }
        let result = try await call(["terminal", "switch", "--terminal", terminal.handle], as: Switch.self)
        let focus = result.result.focus
        guard result._meta.runtimeId == runtime, focus.navigated, focus.handle == terminal.handle,
              focus.tabId == terminal.tabId, let worktreeId = focus.worktreeId,
              worktreeId.utf8.elementsEqual(terminal.worktreeId.utf8)
        else { throw OrcaProblem.unverified }
    }

    private func localAgents(_ agents: AgentList, in terminals: TerminalList) -> [OrcaAgent] {
        let localRows = agents.agents.compactMap { row in row.target.map { ($0, row) } }
        let byTarget = Dictionary(grouping: localRows, by: { $0.0 })
        let terminalAgentsByPane = Dictionary(grouping: localRows.filter { $0.0.surface == .terminal },
                                             by: { $0.0.pane })
        let terminalsByPane = Dictionary(grouping: terminals.terminals.filter { $0.pane != nil }, by: \.pane)
        let terminalsByHandle = Dictionary(grouping: terminals.terminals, by: \.handle)
        return localRows.compactMap { target, row in
            guard byTarget[target]?.count == 1, let worktreeId = row.worktreeId,
                  (1...4096).contains(worktreeId.utf8.count),
                  worktreeId.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            var terminal: OrcaTerminal?
            var disabledReason: String?
            if target.surface == .chat {
                // The proposed chat focus receipt in Orca PR #70179 echoes the requested session
                // even when Orca navigates to a newer conversation in its lineage.
                disabledReason = OrcaProblem.nativeChat.errorDescription
            } else if agents.truncated != true, terminals.truncated != true,
                      terminalAgentsByPane[target.pane]?.count == 1,
                      let matches = terminalsByPane[target.pane], matches.count == 1,
                      let match = matches.first, match.isLive, match.worktreeId.utf8.elementsEqual(worktreeId.utf8),
                      terminalsByHandle[match.handle]?.count == 1 {
                terminal = match
            } else {
                disabledReason = "Orca didn’t confirm one live terminal for this agent."
            }

            return OrcaAgent(target: target, worktreeId: worktreeId, title: row.displayTitle,
                             detail: (row.workspaceDetail + [target.surface.detail]).joined(separator: " · "),
                             phase: row.phase, terminal: terminal, disabledReason: disabledReason)
        }
    }

    private func call<Payload: Decodable>(_ arguments: [String], as: Payload.Type) async throws -> Envelope<Payload> {
        try Task.checkCancellation()
        let data = try await run(arguments + ["--environment", "local", "--json"])
        try Task.checkCancellation()
        guard let reply = try? JSONDecoder().decode(Envelope<Payload>.self, from: data),
              reply.ok, OrcaTarget.uuid(reply._meta.runtimeId) else { throw OrcaProblem.invalidResponse }
        return reply
    }
}
