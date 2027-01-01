import AppKit
import AppActivation
import BeckonActions

@MainActor
struct OrcaBackend {
    let running: () throws -> RunningOrca

    static let system = Self {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")
            .filter { !$0.isTerminated && $0.isFinishedLaunching }
        guard apps.count == 1, let app = apps.first,
              let cli = app.bundleURL?.appending(path: "Contents/Resources/bin/orca"),
              FileManager.default.isExecutableFile(atPath: cli.path) else { throw OrcaProblem.unavailable }
        let process = OrcaProcess(executable: cli)
        return RunningOrca(
            api: OrcaAPI(run: process.run), pid: app.processIdentifier,
            stillRunning: {
                !app.isTerminated && NSRunningApplication(processIdentifier: app.processIdentifier) == app
            },
            isFrontmost: { NSWorkspace.shared.frontmostApplication == app },
            requestActivation: {
                switch try await RunningAppActivation.request(app) {
                case .requested: return true
                case .declined: return false
                case .processChanged: throw OrcaProblem.restarted
                }
            }
        )
    }
}

@MainActor
struct RunningOrca {
    let api: OrcaAPI
    let pid: Int32
    let stillRunning: () -> Bool
    let isFrontmost: () -> Bool
    let requestActivation: () async throws -> Bool
    var waitForActivation: () async throws -> Void = { try await Task.sleep(for: .milliseconds(25)) }

    func checkRunning() throws {
        try Task.checkCancellation()
        guard stillRunning() else { throw OrcaProblem.restarted }
    }

    func select(_ pinned: OrcaAgent, runtime: String) async throws -> AvailableAction.Outcome {
        guard pinned.target.surface == .terminal else { throw OrcaProblem.nativeChat }
        guard let terminal = pinned.terminal else { throw OrcaProblem.missing }
        try checkRunning()
        let updated = try await api.discover(pid: pid)
        try checkRunning()
        guard updated.runtime == runtime else { throw OrcaProblem.restarted }
        guard updated.agents.contains(where: { $0.matchesTerminal(pinned) }) else { throw OrcaProblem.missing }
        try await api.select(terminal, runtime: runtime)
        try checkRunning()
        if isFrontmost() { return .focused }

        // Orca's receipt confirms navigation. macOS separately decides which
        // application comes forward, so observe activation without replaying the switch.
        if try await requestActivation() {
            for _ in 0..<24 {
                try checkRunning()
                if isFrontmost() { return .focused }
                try await waitForActivation()
            }
        }
        try checkRunning()
        return isFrontmost() ? .focused : .selectedInBackground
    }
}
