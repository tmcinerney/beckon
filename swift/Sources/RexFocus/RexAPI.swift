import BeckonActions
import Foundation

struct RexAPI: Sendable {
    enum Operation: String, Encodable { case discover, check, focus, verify }
    struct Request: Encodable {
        let operation: Operation
        let pid: Int32
        let uid = getuid()
        let clientID: String?
        let target: RexTarget?
        let remote: RexRoute?
    }

    private struct Reply: Decodable {
        let problem: String?
        let detail: String?
        let clientID: String?
        let count: Int?
        let panes: [RexPane]?
        let checked: RexTarget?
        let focused: RexTarget?
    }

    private let run: @Sendable ([String]) async throws -> Data
    let remote: RexRoute?

    init(remote: RexRoute? = nil, run: @escaping @Sendable ([String]) async throws -> Data) {
        self.remote = remote
        self.run = run
    }

    func routed(to route: RexRoute, endpoint: String) -> RexAPI {
        RexAPI(remote: route) { args in try await run(["-S", endpoint] + args) }
    }

    func script(_ source: String, request: some Encodable) async throws -> Data {
        let arguments = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try Task.checkCancellation()
        let timeout = remote == nil ? "3s" : "2s"
        let data = try await run(["--autostart=false", "--timeout", timeout, "do", "-e",
                                  source, "--args", arguments, "--json"])
        try Task.checkCancellation()
        return data
    }

    func discover(pid: Int32) async throws -> RexCatalog {
        let reply = try await call(Request(operation: .discover, pid: pid, clientID: nil, target: nil, remote: remote))
        let panes = reply.panes ?? []
        guard let id = reply.clientID, RexTarget.validID(id, kind: "client"), reply.count == panes.count,
              panes.allSatisfy({ $0.target.isValid && (remote?.allows($0.target) ?? true) }),
              Set(panes.map(\.target.hostID)).count <= 1,
              Set(panes.map(\.target.blockID)).count == panes.count else { throw RexProblem.invalidResponse }
        return RexCatalog(client: RexClient(id: id, pid: pid), panes: panes)
    }

    func perform(_ operation: Operation, target: RexTarget, client: RexClient) async throws {
        guard operation != .discover, target.isValid, remote?.allows(target) != false,
              RexTarget.validID(client.id, kind: "client") else {
            throw RexProblem.invalidResponse
        }
        let request = Request(operation: operation, pid: client.pid, clientID: client.id, target: target, remote: remote)
        let reply = try await call(request)
        guard reply.clientID == client.id, (operation == .check ? reply.checked : reply.focused) == target
        else { throw RexProblem.unverified }
    }

    private func call(_ request: Request) async throws -> Reply {
        let source = request.operation == .discover ? RexScript.remoteDiscovery : RexScript.remoteSelection
        let data = try await script(remote == nil ? RexScript.source : source, request: request)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw RexProblem.invalidResponse }
        switch reply.problem {
        case nil: return reply
        case "client": throw RexProblem.clientChanged
        case "missing":
            guard request.operation == .focus || request.operation == .check,
                  let clientID = request.clientID, reply.clientID == clientID else {
                throw RexProblem.unverified
            }
            throw RexProblem.missing
        case "unsupported": throw RexProblem.unsupported
        case "refused":
            let reason = reply.detail?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(180)) }
            throw RexProblem.refused(reason ?? "Check Remote Control in Rex settings.")
        case "verify": throw RexProblem.unverified
        default: throw RexProblem.invalidResponse
        }
    }
}
