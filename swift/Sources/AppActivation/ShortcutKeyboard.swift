import AppKit
import BeckonActions
import Carbon.HIToolbox

/// The recorder and saved references use the same finite set of physical US
/// shortcuts. Exclude Q and W (quit, logout, lock, close and close all).
struct ShortcutChord: Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags
    let label: String

    static let allowed: [String: Self] = {
        let keys = [
            kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
            kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
            kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_R, kVK_ANSI_S,
            kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z,
            kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
            kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9
        ]
        var prefixes: [(String, CGEventFlags)] = [("", [])]
        for (symbol, flag) in [("⌃", CGEventFlags.maskControl), ("⌥", .maskAlternate), ("⇧", .maskShift)] {
            prefixes += prefixes.map { ($0.0 + symbol, $0.1.union(flag)) }
        }
        var chords: [String: Self] = [:]
        for (letter, key) in zip("ABCDEFGHIJKLMNOPRSTUVXYZ0123456789", keys) {
            for (prefix, flags) in prefixes {
                let label = prefix + "⌘" + String(letter)
                chords[label] = Self(code: CGKeyCode(key), flags: flags.union(.maskCommand), label: label)
            }
        }
        return chords
    }()

    static func recorded(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) throws -> Self {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        guard let chord = allowed.values.first(where: {
            $0.code == keyCode && $0.flags.rawValue == flags.rawValue
        }) else { throw ShortcutProblem.unsupported }
        return chord
    }
}

@MainActor
struct ShortcutKeyboard {
    struct Pair {
        let down: @MainActor (pid_t) -> Void
        let up: @MainActor (pid_t) -> Void
    }

    let canPost: @MainActor () -> Bool
    let process: @MainActor (pid_t) -> (any FocusableApplication)?
    let secure: @MainActor () -> Bool
    let busy: @MainActor (CGKeyCode) -> Bool
    let prepare: @MainActor (ShortcutChord) throws -> Pair

    static let system = Self(canPost: { CGPreflightPostEventAccess() },
                             process: { NSRunningApplication(processIdentifier: $0) },
                             secure: { IsSecureEventInputEnabled() },
                             busy: { KeyboardEventPair.isBusy($0) }, prepare: { chord in
        guard let events = KeyboardEventPair(code: chord.code, modifiers: chord.flags, source: .privateState)
        else { throw ShortcutProblem.creation }
        return Pair(down: { events.down().postToPid($0) }, up: { events.up().postToPid($0) })
    })
}

enum ShortcutProblem: LocalizedError, TransientActionError {
    case unsupported, changed, background, permission, secure, busy, creation, release

    var transient: Bool { self == .background || self == .secure || self == .busy }

    var errorDescription: String? {
        switch self {
        case .unsupported: "Use Command with a US letter or digit, except Q and W. Option, Control and Shift are optional."
        case .changed: "The app closed or changed. Open one copy and review the shortcut again."
        case .background: "Bring the assigned app forward before using this shortcut."
        case .permission: "Allow Beckon to post keyboard events in System Settings, then refresh."
        case .secure: "Leave the secure input field before using this shortcut."
        case .busy: "Release the shortcut key and any modifiers, then try again."
        case .release: "Access changed during the shortcut. Check the receiving app before trying again."
        case .creation: "Couldn't prepare the shortcut. No keys were sent."
        }
    }
}
