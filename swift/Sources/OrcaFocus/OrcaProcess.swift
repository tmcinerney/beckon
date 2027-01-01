import Foundation
import IntegrationProcess

/// Invoke the running app’s bundled CLI with a clean local environment.
struct OrcaProcess: Sendable {
    let executable: URL
    var timeout: Duration = .seconds(4)
    var outputLimit = 2 * 1024 * 1024

    func run(arguments: [String]) async throws -> Data {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // The bundled launcher uses /usr/bin/env and a handful of system tools.
        // Inherited ORCA_ variables can change both its executable and target.
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "TMPDIR": FileManager.default.temporaryDirectory.path]
        let process = BoundedProcess(executable: executable, directory: home, environment: environment,
                                     timeout: timeout, outputLimit: outputLimit, shutdown: .kill)
        do {
            return try await process.run(arguments: arguments)
        } catch let failure as BoundedProcess.Failure {
            switch failure {
            case .launch: throw OrcaProblem.unavailable
            case .timeout: throw OrcaProblem.timeout
            case .invalidResponse: throw OrcaProblem.invalidResponse
            }
        }
    }
}
