import AppKit
import BeckonActions

@MainActor
package protocol RexActivityReading: RexControlling {
    func activitySource(for client: RexClient) throws -> ActionActivitySource
}

extension LocalRex: RexActivityReading {
    package func activitySource(for client: RexClient) throws -> ActionActivitySource {
        let running = try app()
        guard running.processIdentifier == client.pid, let url = running.bundleURL else {
            throw RexProblem.clientChanged
        }
        let api = try api(for: running)
        return ActionActivitySource { [self] references in
            // Retain the reviewed process and bundled CLI, even across a PID reuse.
            @MainActor func checkClient() throws {
                guard !running.isTerminated, try app() == running, running.bundleURL == url else {
                    throw RexProblem.clientChanged
                }
            }
            try checkClient()
            let statuses = try await api.activity(for: references, in: client)
            try checkClient()
            return statuses
        }
    }
}

extension RexAPI {
    private struct ActivityRequest: Encodable {
        let uid = getuid()
        let pid: Int32
        let clientID: String
        let targets: [RexTarget]
        let remote: RexRoute?
    }

    private struct ActivityReply: Decodable {
        struct Row: Decodable {
            let target: RexTarget
            let state: String
            let focused: Bool
        }
        let problem: String?
        let clientID: String?
        let count: Int?
        let rows: [Row]?
    }

    func activity(for references: Set<ActionReference>, in client: RexClient) async throws
        -> [ActionReference: ActionActivity] {
        guard !references.isEmpty else { return [:] }
        let targets = references.compactMap(RexTarget.init)
        guard client.pid > 0, RexTarget.validID(client.id, kind: "client"),
              targets.count == references.count, targets.count <= 128,
              targets.allSatisfy({ $0.isValid && (remote?.allows($0) ?? true) }),
              Set(targets.map(\.blockID)).count == targets.count else {
            throw RexProblem.invalidResponse
        }
        let request = ActivityRequest(pid: client.pid, clientID: client.id, targets: targets, remote: remote)
        let data = try await script(remote == nil ? RexScript.activity : RexScript.remoteActivity, request: request)
        guard let reply = try? JSONDecoder().decode(ActivityReply.self, from: data) else {
            throw RexProblem.invalidResponse
        }
        if reply.problem == "client" || reply.clientID != client.id { throw RexProblem.clientChanged }
        let rows = reply.rows ?? []
        guard reply.problem == nil, reply.count == rows.count, rows.count <= references.count else {
            throw RexProblem.invalidResponse
        }
        var result = [ActionReference: ActionActivity]()
        for row in rows {
            let id = row.target.reference
            guard references.contains(id), result[id] == nil else { throw RexProblem.invalidResponse }
            result[id] = ActionActivity(phase: .init(rexState: row.state), focused: row.focused)
        }
        return result
    }
}

extension ActionActivity.Phase {
    init(rexState: String) {
        self = switch rexState {
        case "working": .running
        case "blocked": .waiting
        case "error": .failed
        case "done": .done
        case "idle": .idle
        default: .unknown
        }
    }
}
