import AppKit
import BeckonActions
import Carbon.HIToolbox

/// A held shortcut reproduces the physical down/up pair across the Mac.
/// No attempt to infer a toggle, app preference, recording state or target app.
@MainActor
package final class HeldShortcutActions: ActionProvider {
    nonisolated package static let actionID = ActionID(rawValue: "keyboard.hold")!
    package static let recordingScope = ActionReference(action: actionID, parameters: [:])

    private let keyboard: GlobalKeyboard
    private let decode: @Sendable (ActionReference) -> String?
    private var held: UUID?
    package let descriptor: ActionDescriptor

    package convenience init() { self.init(keyboard: .system) }

    init(keyboard: GlobalKeyboard) {
        self.keyboard = keyboard
        descriptor = Self.description(id: Self.actionID)
        decode = { target in target.parameters.count == 1 ? target.parameters["shortcut"] : nil }
    }

    package init(savedID: ActionID, decode: @escaping @Sendable (ActionReference) -> String?) {
        self.keyboard = .system
        self.decode = decode
        descriptor = Self.description(id: savedID)
    }

    private static func description(id: ActionID) -> ActionDescriptor {
        ActionDescriptor(id: id, name: "Global shortcut",
                         disclosure: "This shortcut goes to the whole Mac, including the frontmost app. Check the combination before enabling. A key light shows when the shortcut is held. Check the receiving app for the result.",
                         emptyMessage: "Record a global shortcut for this key.", trigger: .hold,
                         showWhenEmpty: false, setup: .init(usesKeystrokes: true), instructions: { _ in
            HoldInstructions(gesture: "While held", guidance: "Press sends key down. Release sends key up. The receiving app decides how to handle taps and holds.")
        })
    }

    package static func choice(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) throws -> ActionChoice {
        let chord = try ShortcutChord.recorded(keyCode, modifiers)
        let target = ActionReference(action: actionID, parameters: ["shortcut": chord.label])
        return ActionChoice(id: target, detail: chord.label, state: "Global",
                            help: "Mirrors the key press and release across the Mac.", trigger: .hold)
    }

    private func chord(for target: ActionReference) -> ShortcutChord? {
        guard target.action == id, target.isValid, let label = decode(target),
              let chord = ShortcutChord.allowed[label], label.utf8.elementsEqual(chord.label.utf8) else { return nil }
        return chord
    }

    package func title(for target: ActionReference) -> String? {
        chord(for: target).map { "Global · \($0.label)" }
    }

    package func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        try Task.checkCancellation()
        let valid = targets.compactMap { target in chord(for: target).map { (target, $0) } }
        guard !valid.isEmpty else { return [] }
        let blocked: ShortcutProblem? = keyboard.canPost() ? nil : .permission
        return valid.sorted { $0.1.label < $1.1.label }.map { target, chord in
            AvailableAction(id: target, detail: "System-wide · \(chord.label)",
                            state: blocked == nil ? "Global" : "Setup", help: disclosure,
                            disabledReason: blocked?.localizedDescription) { [self] in
                if let blocked { throw blocked }
                return try begin(chord)
            }
        }
    }

    private func begin(_ chord: ShortcutChord) throws -> ActionRelease {
        guard held == nil, !keyboard.busy(chord.code) else { throw ShortcutProblem.busy }
        guard keyboard.canPost() else { throw ShortcutProblem.permission }
        guard !keyboard.secure() else { throw ShortcutProblem.secure }
        let pair = try keyboard.prepare(chord)
        try Task.checkCancellation()
        let token = UUID()
        held = token
        pair.down()
        return { [self] in
            guard held == token else { return }
            held = nil
            // Even cancellation or loss of access must allow one matching up attempt.
            pair.up()
            guard keyboard.canPost() else { throw ShortcutProblem.release }
        }
    }
}

@MainActor
struct GlobalKeyboard {
    struct Pair {
        let down: @MainActor () -> Void
        let up: @MainActor () -> Void
    }

    let canPost: @MainActor () -> Bool
    let secure: @MainActor () -> Bool
    let busy: @MainActor (CGKeyCode) -> Bool
    let prepare: @MainActor (ShortcutChord) throws -> Pair

    static let system = Self(canPost: { CGPreflightPostEventAccess() }, secure: { IsSecureEventInputEnabled() },
                             busy: { KeyboardEventPair.isBusy($0) }, prepare: { chord in
        try paired(chord) { $0.post(tap: .cghidEventTap) }
    })

    static func paired(_ chord: ShortcutChord, submit: @escaping @MainActor (CGEvent) -> Void) throws -> Pair {
        guard let keys = KeyboardEventPair(code: chord.code, modifiers: chord.flags, source: .hidSystemState)
        else { throw ShortcutProblem.creation }
        return Pair(down: { submit(keys.down()) }, up: { submit(keys.up()) })
    }
}
