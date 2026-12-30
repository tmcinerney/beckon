import Combine

struct AgentLightReceipt: Equatable, Sendable {
    let batch: Int
    let key: Int
    let request: Int
}

/// A single visit to an agent layer. Only the first requested colour for
/// each cap and its possible retry belong here. Later presses, status
/// changes and resets have their own latest-request display.
package struct AgentLightSummary: Equatable, Sendable {
    fileprivate let position: LayerPosition
    fileprivate let batch: Int
    fileprivate var requests = [Int: Int]()
    package fileprivate(set) var statuses = [Int: GlowStatus]()
    package var layer: Int { position.layer }
}

/// In-memory totals since startup or Clear all. Never retain app identities,
/// shortcuts, provider output, profile names or dictated content here.
@MainActor
package final class SessionOutcomes: ObservableObject {
    package struct Lights: Equatable {
        let position: LayerPosition
        package var layer: Int { position.layer }
        package let report: KeyLightReport
    }

    package struct Counts: Equatable {
        package fileprivate(set) var foreground = 0
        package fileprivate(set) var background = 0
        package fileprivate(set) var shortcuts = 0
        package fileprivate(set) var holds = 0
        package fileprivate(set) var releases = 0
        package fileprivate(set) var interrupted = 0
        package fileprivate(set) var failures = 0
    }

    @Published package private(set) var counts = Counts()
    @Published package private(set) var lastUpdate: Lights?
    @Published package private(set) var lastRestore: Lights?
    @Published package private(set) var agentLights: AgentLightSummary?

    func record(_ result: BindingService.Result) {
        switch result {
        case .focused: counts.foreground += 1
        case .selectedInBackground: counts.background += 1
        case .submitted: counts.shortcuts += 1
        case .holding: counts.holds += 1
        case .released: counts.releases += 1
        case .failed: counts.failures += 1
        case .switching, .completed, .held, .busy, .requires: break
        }
    }

    func releasedOnInterruption() {
        counts.releases += 1
        counts.interrupted += 1
    }

    func record(_ report: KeyLightReport, at position: LayerPosition) {
        let value = Lights(position: position, report: report)
        if report.restoring { lastRestore = value } else { lastUpdate = value }
    }

    func record(_ entry: AgentLightReceipt, status: GlowStatus, at position: LayerPosition) {
        var next = agentLights ?? AgentLightSummary(position: position, batch: entry.batch)
        if status == .sent {
            if next.batch != entry.batch || next.position != position {
                next = AgentLightSummary(position: position, batch: entry.batch)
            }
            next.requests[entry.key] = entry.request
        } else {
            guard next.batch == entry.batch, next.position == position,
                  next.requests[entry.key] == entry.request, next.statuses[entry.key] == .sent else { return }
        }
        next.statuses[entry.key] = status
        agentLights = next
    }

    /// A layer change hides the live indicator but the session summary can
    /// still be waiting for this operation. Don't recreate cleared history.
    func finishPending(_ report: KeyLightReport, at position: LayerPosition) {
        let last = report.restoring ? lastRestore : lastUpdate
        guard report.status != .sent, last?.position == position,
              last?.report.status == .sent, last?.report.count == report.count else { return }
        record(report, at: position)
    }

    func newConnection() {
        lastUpdate = nil
        lastRestore = nil
        agentLights = nil
    }

    func clear() {
        counts = Counts()
        newConnection()
    }
}
