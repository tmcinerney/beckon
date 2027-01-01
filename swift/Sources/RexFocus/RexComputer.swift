import BeckonActions
import CryptoKit
import Foundation

/// Only identifiers travel in bindings. The saved record and address must
/// still exist locally before discovery, a status read or a switch.
struct RexComputer: Equatable, Sendable {
    let id: ActionID
    let name: String
    let endpoint: String
    let expectedHost: String?
    let usesLocalSocketPath: Bool

    // Editing the address of a saved computer requires opting in again.
    var revision: UInt {
        let route = ["ssh-agent-v2", endpoint, expectedHost ?? ""].joined(separator: "\0")
        return SHA256.hash(data: Data(route.utf8)).prefix(8).reduce(0) { ($0 << 8) | UInt($1) }
    }

    init?(_ host: RexDirectory.Host, socket: String?) {
        guard let saved = host.id, RexTarget.validID(saved, kind: "host"),
              let action = ActionID(rawValue: "rex.remote." + saved.dropFirst(5).lowercased()),
              Self.validName(host.label), let endpoint = host.endpoints?.first,
              host.host_id.map({ UUID(uuidString: $0) != nil }) ?? true,
              var url = URLComponents(string: endpoint), url.scheme == "ssh", let address = url.host,
              !address.isEmpty, !address.hasPrefix("-"), url.password == nil, url.query == nil,
              url.fragment == nil, !endpoint.contains(where: \.isWhitespace) else { return nil }
        // Bare SSH asks the remote login helper to start a missing Rex server.
        // Always dial one explicit socket. Never try a second address.
        usesLocalSocketPath = url.path.isEmpty
        if usesLocalSocketPath {
            guard let socket, let path = URLComponents(string: socket), path.scheme == "unix" else { return nil }
            url.percentEncodedPath = path.percentEncodedPath
        }
        guard url.path.hasPrefix("/"), url.path.count > 1, let explicit = url.string else { return nil }
        self.id = action
        self.name = host.label
        self.endpoint = explicit
        self.expectedHost = host.host_id
    }

    static func validName(_ name: String) -> Bool {
        (1...64).contains(name.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

struct RexRoute: Encodable, Sendable {
    let localHost: String
    let expectedHost: String?
    let label: String
    let version: String

    func allows(_ target: RexTarget) -> Bool {
        target.hostID != localHost && (expectedHost == nil || expectedHost == target.hostID)
    }
}

struct RexDirectory: Decodable, Sendable {
    struct Host: Decodable {
        let id: String?
        let label: String
        let endpoints: [String]?
        let host_id: String?
    }

    struct Viewer: Decodable, Equatable {
        let label: String
        let version: String
        let platform: String
    }

    let localHost: String
    let clientID: String
    let viewer: Viewer
    let socket: String?
    let hosts: [Host]?

    var computers: [RexComputer] {
        let entries = hosts ?? []
        let names = Dictionary(grouping: entries, by: { $0.label.lowercased() })
        let ids = Dictionary(grouping: entries, by: { $0.id?.lowercased() })
        return entries.compactMap { host in
            guard names[host.label.lowercased()]?.count == 1, ids[host.id?.lowercased()]?.count == 1,
                  host.host_id != localHost else { return nil }
            return RexComputer(host, socket: socket)
        }
    }
}

extension RexAPI {
    func directory(pid: Int32) async throws -> RexDirectory {
        struct Identity: Encodable {
            let uid = getuid()
            let pid: Int32
        }
        guard remote == nil, pid > 0 else { throw RexProblem.invalidResponse }
        let data = try await script(RexScript.computers, request: Identity(pid: pid))
        guard let directory = try? JSONDecoder().decode(RexDirectory.self, from: data),
              UUID(uuidString: directory.localHost) != nil,
              RexTarget.validID(directory.clientID, kind: "client"),
              directory.viewer.platform == "macos", RexComputer.validName(directory.viewer.label),
              !directory.viewer.version.isEmpty else { throw RexProblem.clientChanged }
        return directory
    }
}
