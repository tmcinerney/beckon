import Foundation

/// Placement is a suggestion for empty controls, never an assignment or an approval.
public enum ActionRole: Sendable { case general, agent, dictation }

public struct HoldInstructions: Hashable, Sendable {
    public let gesture: String
    public let guidance: String

    public init(gesture: String, guidance: String) {
        self.gesture = gesture
        self.guidance = guidance
    }
}

/// The host displays setup controls. Only a user gesture may request access
/// or reopen an explicitly identified companion.
public struct ActionSetup: Sendable {
    public let usesKeystrokes: Bool
    public let appName: String?
    public let closedApplication: @MainActor @Sendable () -> URL?

    public init(usesKeystrokes: Bool = false, appName: String? = nil,
                closedApplication: @escaping @MainActor @Sendable () -> URL? = { nil }) {
        self.usesKeystrokes = usesKeystrokes
        self.appName = appName
        self.closedApplication = closedApplication
    }
}

/// An optional, pure conversion from user input to a portable identifier.
/// A draft never receives an operation. As with discovered choices, the host
/// resolves the saved reference again before it can run.
public struct ManualActionEntry: Sendable {
    public let buttonTitle: String
    public let prompt: String
    public let placeholder: String
    public let guidance: String
    public let makeChoice: @Sendable (_ label: String, _ input: String) -> ActionChoice?

    public init(buttonTitle: String, prompt: String, placeholder: String, guidance: String,
                makeChoice: @escaping @Sendable (_ label: String, _ input: String) -> ActionChoice?) {
        self.buttonTitle = buttonTitle
        self.prompt = prompt
        self.placeholder = placeholder
        self.guidance = guidance
        self.makeChoice = makeChoice
    }
}

public struct ActionDescriptor: Sendable {
    public let id: ActionID
    public let name: String
    public let disclosure: String
    public let emptyMessage: String
    public let trigger: ActionTrigger
    public let role: ActionRole
    public var isAgentTap: Bool { role == .agent && trigger == .tap }
    public let failuresAreTargetSpecific: Bool
    public let showWhenEmpty: Bool
    public let setup: ActionSetup
    public let manualEntry: ManualActionEntry?
    public let instructions: @Sendable (ActionReference) -> HoldInstructions?

    public init(id: ActionID, name: String, disclosure: String, emptyMessage: String,
                trigger: ActionTrigger = .tap, role: ActionRole = .general,
                failuresAreTargetSpecific: Bool = false, showWhenEmpty: Bool = true,
                setup: ActionSetup = .init(), manualEntry: ManualActionEntry? = nil,
                instructions: @escaping @Sendable (ActionReference) -> HoldInstructions? = { _ in nil }) {
        self.id = id
        self.name = name
        self.disclosure = disclosure
        self.emptyMessage = emptyMessage
        self.trigger = trigger
        self.role = role
        self.failuresAreTargetSpecific = failuresAreTargetSpecific
        self.showWhenEmpty = showWhenEmpty
        self.setup = setup
        self.manualEntry = manualEntry
        self.instructions = instructions
    }
}
