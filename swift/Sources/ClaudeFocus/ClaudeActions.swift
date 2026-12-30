import AppKit
import BeckonActions

@MainActor
package struct ClaudeActions: ActionProvider {
    package static let integration = Integration(
        id: ActionID(rawValue: "app.claude")!, name: "Claude Desktop",
        summary: "Open an existing Claude conversation by its link.",
        actions: [ClaudeConversation.actionID]
    ) { [ClaudeActions()] }

    package let descriptor = ActionDescriptor(
        id: ClaudeConversation.actionID,
        name: "Open Claude conversation",
        disclosure: """
            Sends the saved link to Claude Desktop. Beckon can confirm only that macOS accepted it. \
            Claude may show recent chats if the link no longer resolves. If Claude quits during the request, macOS may reopen it.
            """,
        emptyMessage: "Add a link to an existing Claude conversation.",
        role: .agent,
        manualEntry: ManualActionEntry(
            buttonTitle: "Add conversation", prompt: "Conversation link or ID",
            placeholder: "https://claude.ai/chat/…",
            guidance: "Give the key a short label. Paste the chat’s address from your browser’s address bar or its conversation UUID. You can keep the chat private.",
            makeChoice: { label, input in ClaudeConversation(label: label, input: input)?.choice }
        )
    )

    private let workspace: ClaudeWorkspace

    package init() { self.init(workspace: .system) }
    init(workspace: ClaudeWorkspace) { self.workspace = workspace }

    package func title(for target: ActionReference) -> String? {
        ClaudeConversation(target)?.label
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        try Task.checkCancellation()
        let conversations = targets.compactMap(ClaudeConversation.init).sorted {
            ($0.label, $0.uuid.uuidString) < ($1.label, $1.uuid.uuidString)
        }
        guard !conversations.isEmpty else { return [] }
        let reviewed = workspace.running()
        let disabledReason = reviewed == nil ? ClaudeProblem.unavailable.errorDescription : nil
        return conversations.map { conversation in
            AvailableAction(id: conversation.reference, detail: "Claude Desktop",
                            state: reviewed == nil ? "Unavailable" : "Link only",
                            help: ClaudeConversation.linkHelp, disabledReason: disabledReason,
                            displayTitle: conversation.label) {
                try Task.checkCancellation()
                guard let reviewed else { throw ClaudeProblem.unavailable }
                guard workspace.running() == reviewed else { throw ClaudeProblem.changed }
                let received: ClaudeProcess?
                do {
                    received = try await workspace.open(conversation.url, reviewed.bundleURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    throw ClaudeProblem.unconfirmed
                }
                try Task.checkCancellation()
                guard received == reviewed, workspace.running() == reviewed else { throw ClaudeProblem.unconfirmed }
                return .submitted
            }
        }
    }
}

private struct ClaudeConversation {
    static let actionID = ActionID(rawValue: "claude.conversation")!
    static let linkHelp = "Claude Desktop opens this link. Check that it shows the intended chat."
    let uuid: UUID
    let label: String

    private static let webPrefix = "https://claude.ai/chat/"
    private static let appPrefix = "claude://claude.ai/chat/"

    var reference: ActionReference {
        ActionReference(action: Self.actionID, parameters: ["id": uuid.uuidString.lowercased(), "label": label])
    }

    var url: URL { URL(string: Self.appPrefix + uuid.uuidString.lowercased())! }

    var choice: ActionChoice {
        ActionChoice(id: reference, detail: "Claude Desktop", state: "Link only",
                     help: Self.linkHelp, displayTitle: label)
    }

    init?(label: String, input: String) {
        let clean = label.trimmingCharacters(in: CharacterSet(charactersIn: " ")).precomposedStringWithCanonicalMapping
        guard (1...32).contains(clean.count), clean.utf8.count <= 96,
              clean.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{M}\p{N} .,:&()'’!?_-]*/) != nil else { return nil }
        let input = input.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        let prefix = [Self.webPrefix, Self.appPrefix].first(where: { input.hasPrefix($0) })
        let id = input.dropFirst(prefix?.count ?? 0)
        guard id.wholeMatch(of: /[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/) != nil,
              let uuid = UUID(uuidString: String(id)) else { return nil }
        self.label = clean
        self.uuid = uuid
    }

    init?(_ reference: ActionReference) {
        guard reference.action == Self.actionID, let id = reference.parameters["id"],
              let label = reference.parameters["label"] else { return nil }
        self.init(label: label, input: id)
        guard self.reference == reference else { return nil }
    }
}

enum ClaudeProblem: LocalizedError, Equatable {
    case unavailable, changed, unconfirmed

    var errorDescription: String? {
        switch self {
        case .unavailable: "Open one signed copy of Claude Desktop and review this binding again."
        case .changed: "Claude Desktop closed or changed. Review the binding before using it again."
        case .unconfirmed: "Beckon couldn’t confirm delivery to the reviewed copy of Claude Desktop. Check Claude before trying again."
        }
    }
}
