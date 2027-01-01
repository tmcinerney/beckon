import AppKit
import BeckonActions

@MainActor
package struct ShortcutActions: ActionProvider {
    package var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, failuresAreTargetSpecific: true,
              showWhenEmpty: false, setup: .init(usesKeystrokes: true))
    }
    nonisolated package static let actionID = ActionID(rawValue: "application.shortcut")!
    package let id = actionID
    package let failuresAreTargetSpecific = true
    package let name = "App shortcut"
    package let emptyMessage = "Choose a running app and record a shortcut."
    package let disclosure = """
        Sends the US key combination only while the reviewed app is frontmost. \
        Its effect depends on the active window and keyboard layout. Delivery can’t be confirmed.
        """

    private let workspace: FocusAppWorkspace
    private let keyboard: ShortcutKeyboard
    private let focus: FocusAppActions

    package init() { self.init(workspace: .system, keyboard: .system) }

    init(workspace: FocusAppWorkspace, keyboard: ShortcutKeyboard) {
        self.workspace = workspace
        self.keyboard = keyboard
        focus = FocusAppActions(workspace: workspace)
    }

    package static func choice(for app: ActionReference, keyCode: UInt16,
                               modifiers: NSEvent.ModifierFlags) throws -> ActionChoice {
        guard FocusAppActions().title(for: app) != nil else { throw ShortcutProblem.changed }
        let chord = try ShortcutChord.recorded(keyCode, modifiers)
        var fields = app.parameters
        fields["shortcut"] = chord.label
        return ActionChoice(id: ActionReference(action: actionID, parameters: fields),
                            detail: chord.label, state: "Frontmost only", help: fields["path"] ?? "")
    }

    package static func app(for target: ActionReference) -> ActionReference? {
        Self().parse(target)?.app
    }

    private func parse(_ target: ActionReference) -> (app: ActionReference, title: String, chord: ShortcutChord)? {
        var fields = target.parameters
        guard target.action == id, let label = fields.removeValue(forKey: "shortcut"),
              let chord = ShortcutChord.allowed[label], chord.label.utf8.elementsEqual(label.utf8) else { return nil }
        let app = ActionReference(action: FocusAppActions.actionID, parameters: fields)
        guard let title = focus.title(for: app) else { return nil }
        return (app, title, chord)
    }

    package func title(for target: ActionReference) -> String? {
        parse(target).map { "\($0.title) · \($0.chord.label)" }
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        try Task.checkCancellation()
        guard !targets.isEmpty else { return [] }
        let running = focus.candidates()
        let blocked: ShortcutProblem? = keyboard.canPost() ? nil : .permission
        return targets.compactMap { target -> AvailableAction? in
            guard let (app, title, chord) = parse(target),
                  let process = running.first(where: { focus.reference(for: $0) == app }) else { return nil }
            let pid = process.processIdentifier
            let help = [title, app.parameters["bundleID"], app.parameters["path"], blocked?.localizedDescription]
                .compactMap { $0 }.joined(separator: "\n")
            return AvailableAction(id: target, detail: chord.label, state: "Frontmost only", help: help,
                                   disabledReason: blocked?.localizedDescription) {
                if let blocked { throw blocked }
                try Task.checkCancellation()
                let pair = try keyboard.prepare(chord)
                guard process.processIdentifier == pid, focus.reference(for: process) == app,
                      focus.candidates().contains(where: { process.isEqual($0) && focus.reference(for: $0) == app })
                else { throw ShortcutProblem.changed }
                guard keyboard.canPost() else { throw ShortcutProblem.permission }
                guard !keyboard.secure() else { throw ShortcutProblem.secure }
                guard !keyboard.busy(chord.code) else { throw ShortcutProblem.busy }
                guard process.isEqual(keyboard.process(pid)) else { throw ShortcutProblem.changed }
                guard process.isEqual(workspace.frontmost()) else { throw ShortcutProblem.background }
                try Task.checkCancellation()
                // No suspension, cancellation point or retargeting between the two posts.
                pair.down(pid)
                pair.up(pid)
                return .submitted
            }
        }.sorted { ($0.choice.help, $0.choice.detail) < ($1.choice.help, $1.choice.detail) }
    }
}
