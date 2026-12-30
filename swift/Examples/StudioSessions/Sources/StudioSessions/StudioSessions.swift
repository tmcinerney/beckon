import BeckonActions

/// An independent in-memory example. Replace only the session source and
/// selection operation when adapting it to an application's supported API.
public enum StudioSessions {
    fileprivate static let select = ActionID(rawValue: "example.studio.select")!

    public static let integration = Integration(
        id: ActionID(rawValue: "example.studio")!, name: "Studio",
        summary: "Select a sample session and show its activity.", actions: [select]
    ) { [Sessions()] }
}

@MainActor
private final class Sessions: ActionProvider {
    let descriptor = ActionDescriptor(
        id: StudioSessions.select, name: "Select a Studio session",
        disclosure: "Changes the selection in the sample session list.",
        emptyMessage: "No sessions available.", role: .agent
    )

    private struct Session {
        let key: String
        let title: String
        let phase: ActionActivity.Phase

        var reference: ActionReference {
            ActionReference(action: StudioSessions.select, parameters: ["session": key])
        }
    }

    private let sessions = [
        Session(key: "layout", title: "Layout review", phase: .running),
        Session(key: "icons", title: "Icon export", phase: .done)
    ]
    private var selected: ActionReference?

    func title(for target: ActionReference) -> String? {
        sessions.first { $0.reference == target }?.title
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        try Task.checkCancellation()
        let activity = ActionActivitySource { [self] requested in
            var states: [ActionReference: ActionActivity] = [:]
            for session in sessions where requested.contains(session.reference) {
                states[session.reference] = .init(phase: session.phase, focused: session.reference == selected)
            }
            return states
        }
        return sessions.map { session in
            AvailableAction(id: session.reference, detail: "Studio", state: session.phase.label,
                            help: descriptor.disclosure, activitySource: activity) { [self] in
                try Task.checkCancellation()
                selected = session.reference
                return .completed
            }
        }
    }
}
