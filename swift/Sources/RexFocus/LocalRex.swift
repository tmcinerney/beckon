import BeckonActions
import AppKit

@MainActor
package final class LocalRex: RexControlling {
    package init() {}

    func app() throws -> NSRunningApplication {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex")
            .filter { !$0.isTerminated && $0.isFinishedLaunching }
        guard apps.count == 1, let app = apps.first else { throw RexProblem.unavailable }
        return app
    }

    func api(for app: NSRunningApplication, timeout: Duration = .seconds(5)) throws -> RexAPI {
        guard let executable = app.bundleURL?
            .appending(path: "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"),
            FileManager.default.isExecutableFile(atPath: executable.path) else { throw RexProblem.unavailable }
        let process = RexProcess(executable: executable, timeout: timeout)
        return RexAPI { try await process.run(arguments: $0) }
    }

    package func discover() async throws -> RexCatalog {
        let running = try app()
        return try await api(for: running).discover(pid: running.processIdentifier)
    }

    package func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        let running = try app()
        guard running.processIdentifier == client.pid else { throw RexProblem.clientChanged }
        let api = try api(for: running)
        return try await RexActivation(running).select { operation in
            try await api.perform(operation, target: target, client: client)
        }
    }
}
