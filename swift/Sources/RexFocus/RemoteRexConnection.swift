import AppKit

/// The running local app and its server-side client are independent of
/// the viewer ID assigned by the remote server. Revalidate both on use.
@MainActor
struct RemoteRexConnection {
    let local: RexAPI
    let pid: Int32
    let activation: RexActivation

    static func running(timeout: Duration = .seconds(5)) throws -> Self {
        let rex = LocalRex()
        let app = try rex.app()
        let api = try rex.api(for: app, timeout: timeout)
        let activation = RexActivation(app)
        let url = app.bundleURL
        let reviewed = RexActivation(stillRunning: {
            activation.stillRunning() && (try? rex.app()) == app && app.bundleURL == url
        }, isFrontmost: activation.isFrontmost, requestActivation: activation.requestActivation)
        return Self(local: api, pid: app.processIdentifier, activation: reviewed)
    }

    func route(to computer: RexComputer, using directory: RexDirectory) throws -> RexAPI {
        guard activation.stillRunning(), directory.computers.contains(computer) else {
            throw RexProblem.clientChanged
        }
        let route = RexRoute(localHost: directory.localHost, expectedHost: computer.expectedHost,
                             label: directory.viewer.label, version: directory.viewer.version)
        return local.routed(to: route, endpoint: computer.endpoint)
    }

    func check(_ computer: RexComputer, against original: RexDirectory) async throws {
        guard activation.stillRunning() else { throw RexProblem.clientChanged }
        let fresh = try await local.directory(pid: pid)
        guard activation.stillRunning(), fresh.localHost == original.localHost, fresh.clientID == original.clientID,
              fresh.viewer == original.viewer, fresh.computers.contains(computer) else {
            throw RexProblem.clientChanged
        }
    }
}
