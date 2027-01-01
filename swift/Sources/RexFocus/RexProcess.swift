import Foundation
import IntegrationProcess

/// Use the bundled client without inherited session selectors or a PATH lookup.
struct RexProcess: Sendable {
    let executable: URL
    var timeout: Duration = .seconds(5)
    var outputLimit = 512 * 1024

    // The opt-in SSH route uses a separate CLI connection. Never inherit
    // agent access for local discovery, or ask Rex to forward an agent.
    func options(arguments: [String], inherited: [String: String]) -> (environment: [String: String], limit: Duration) {
        let allowed = ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME",
                       "XDG_DATA_HOME", "XDG_RUNTIME_DIR"]
        var environment = inherited.filter { allowed.contains($0.key) }
        guard arguments.first == "-S", let address = arguments.dropFirst().first,
              let route = URLComponents(string: address), route.scheme == "ssh",
              route.path.hasPrefix("/"), route.path.count > 1 else { return (environment, timeout) }
        if let socket = inherited["SSH_AUTH_SOCK"], socket.hasPrefix("/") {
            environment["SSH_AUTH_SOCK"] = socket
        }
        // A selection can wait for the GUI acknowledgement, then read back
        // the result. Discovery and polling have no such wait.
        let selecting = arguments.contains(RexScript.remoteSelection)
        return (environment, min(timeout, selecting ? .seconds(4) : .milliseconds(2500)))
    }

    func run(arguments: [String]) async throws -> Data {
        let (environment, limit) = options(arguments: arguments, inherited: ProcessInfo.processInfo.environment)
        let process = BoundedProcess(executable: executable, directory: FileManager.default.homeDirectoryForCurrentUser,
                                     environment: environment, timeout: limit, outputLimit: outputLimit,
                                     shutdown: .terminate)
        do {
            return try await process.run(arguments: arguments)
        } catch let failure as BoundedProcess.Failure {
            switch failure {
            case .launch: throw RexProblem.unavailable
            case .timeout: throw RexProblem.timeout
            case .invalidResponse: throw RexProblem.invalidResponse
            }
        }
    }
}
