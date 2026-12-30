import Combine
import CreatorMicroMonitor
import Foundation

/// An explicit, time-limited stderr trace for a single acceptance run. The
/// allowlist excludes application and device identities and error details.
@MainActor
final class PreviewDiagnostics {
    private let now: () -> TimeInterval
    private let deadline: TimeInterval
    private let output: (String) -> Void
    private var lastTraceID: Int?

    init?(arguments: [String], now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
          output: @escaping (String) -> Void = {
              try? FileHandle.standardError.write(contentsOf: Data(($0 + "\n").utf8))
          }) {
        guard arguments.contains("--diagnostics") else { return nil }
        self.now = now
        deadline = now() + 900
        self.output = output
    }

    func observe(_ monitor: PadMonitor, subscriptions: inout Set<AnyCancellable>, visible: @escaping () -> Bool) {
        monitor.$session.sink { [self] session in
            guard now() < deadline else { return }
            trace(session, visible: visible())
        }.store(in: &subscriptions)
        monitor.bindings.$result.compactMap { $0 }.sink { [self] result in
            guard now() < deadline else { return }
            output("preview action=\(result.traceLabel)")
        }.store(in: &subscriptions)
        monitor.$keyLightReport.compactMap { $0 }.sink { [self] report in
            guard now() < deadline else { return }
            let kind = report.restoring ? "restore" : "update"
            output("preview lights=\(kind) count=\(report.count) result=\(report.status)")
        }.store(in: &subscriptions)
        monitor.$glowStatus.compactMap { $0 }.sink { [self] status in
            guard now() < deadline else { return }
            output("preview lights=layer result=\(status)")
        }.store(in: &subscriptions)
    }

    private func trace(_ session: MonitorSession, visible: Bool) {
        var fields = ["link=\(session.link)", "transport=\(session.transport?.rawValue ?? "none")",
                      "layout=\(session.layout?.profiles.count ?? 0)",
                      "layers=\(session.layout?.profiles.first?.count ?? 0)",
                      "layer=\(session.active?.layer ?? 0)", "edges=\(session.rawEdges)",
                      "control=\(session.control.traceLabel)",
                      "pairs=\(session.completed)", "cancelled=\(session.cancelled)",
                      "visible=\(visible)"]
        if let item = session.history.first, item.id != lastTraceID {
            fields += ["event=\(item.kind.rawValue)", "key=\(item.key ?? 0)", "ms=\(item.duration ?? 0)"]
            lastTraceID = item.id
        }
        output("preview " + fields.joined(separator: " "))
    }
}

private extension BindingService.Result {
    var traceLabel: String {
        switch self {
        case .switching: "requested"
        case .focused: "focused"
        case .selectedInBackground: "background"
        case .completed: "completed"
        case .submitted: "submitted"
        case .failed: "failed"
        case .holding: "shortcutDown"
        case .released: "shortcutUp"
        case .requires, .held: "gestureMismatch"
        case .busy: "busy"
        }
    }
}
