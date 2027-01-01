import CreatorMicroMonitor
import Foundation

struct KeyLegend: Equatable {
    let title: String
    let symbol: String?
    private(set) var artwork: FaceArtwork?

    var isGlyph: Bool {
        title.isEmpty || (title.count == 1 && symbol == nil)
    }

    init(binding: PadBinding) {
        if ["KC_NONE", "KC_NO"].contains(binding.code) {
            title = "—"
            symbol = nil
            return
        }
        if let icon = binding.icon, let face = Self.saved(icon) {
            self = face
            return
        }
        if let known = Self.keyboardKeys[binding.code] {
            title = known.title
            symbol = known.symbol
            return
        }
        let name = binding.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if binding.kind == .vendorIntegration {
            title = Self.shortCode(binding.detail)
            symbol = nil
        } else if name.isEmpty || name == binding.code {
            title = Self.shortCode(binding.code)
            symbol = nil
        } else {
            title = name
            symbol = Self.symbol(for: name) ?? (binding.kind == .deviceMacro ? "command" : nil)
        }
    }

    init(_ title: String, _ symbol: String? = nil, artwork: FaceArtwork? = nil) {
        self.title = title
        self.symbol = symbol
        self.artwork = artwork
    }

    private static func shortCode(_ code: String) -> String {
        let suffix = code.hasPrefix("KC_") ? String(code.dropFirst(3)) : code
        return suffix.replacingOccurrences(of: "_", with: " ")
    }

    private static func symbol(for name: String) -> String? {
        let words = Set(name.lowercased().split { !$0.isLetter }.map(String.init))
        let symbols: [(Set<String>, String)] = [
            (["mic", "microphone", "dictate", "dictation", "talk"], "mic"),
            (["search", "find"], "magnifyingglass"),
            (["home"], "house"),
            (["approve", "accept"], "checkmark.circle"),
            (["model", "picker"], "list.bullet.rectangle"),
            (["overview", "list"], "list.bullet"),
            (["escape", "cancel"], "xmark.circle"),
            (["expand", "fullscreen"], "viewfinder"),
            (["send", "submit"], "paperplane"),
            (["pause"], "pause"),
            (["play"], "play"),
            (["stop"], "stop"),
            (["mute", "silence"], "speaker.slash"),
            (["copy"], "doc.on.doc"),
            (["paste", "clipboard"], "list.clipboard"),
            (["undo"], "arrow.uturn.backward"),
            (["redo"], "arrow.uturn.forward"),
            (["record"], "record.circle"),
            (["settings", "preferences"], "gearshape"),
        ]
        return symbols.first(where: { !words.isDisjoint(with: $0.0) })?.1
    }

    private static let keyboardKeys: [String: KeyLegend] = [
        "KC_ESC": .init("Esc"),
        "KC_TAB": .init("Tab"),
        "KC_UP": .init("Up", "arrow.up"),
        "KC_DOWN": .init("Down", "arrow.down"),
        "KC_LEFT": .init("Left", "arrow.left"),
        "KC_RIGHT": .init("Right", "arrow.right"),
        "KC_SPACE": .init("Space"),
        "KC_SPC": .init("Space"),
        "KC_ENT": .init("Return", "return"),
        "KC_ENTER": .init("Return", "return"),
        "KC_BSPC": .init("Delete", "delete.left"),
        "KC_DEL": .init("Delete", "delete.right"),
        "KC_VOLU": .init("Volume +", "speaker.wave.3"),
        "KC_VOLD": .init("Volume −", "speaker.wave.1"),
        "KC_MUTE": .init("Mute", "speaker.slash"),
    ]
}

struct FastPressFeedback: Equatable {
    let id: Int
    let key: PhysicalKey

    init?(_ reading: Reading) {
        guard reading.kind == .up, let position = reading.position, let number = reading.key,
              let duration = reading.duration, duration <= 160 else { return nil }
        id = reading.id
        key = PhysicalKey(position: position, number: number)
    }

}

struct PressFeedbackSnapshot: Equatable {
    let latestID: Int?
    let interruptionID: Int?
    let releases: [FastPressFeedback]
    let enabled: Bool

    init(session: MonitorSession, position: LayerPosition, enabled: Bool) {
        latestID = session.history.first?.id
        self.enabled = enabled && session.link == .connected && session.active == position
        let interruption = session.history.firstIndex { reading in
            switch reading.kind {
            case .layer, .attached, .detached, .cancelled: return true
            case .down, .up, .ignored: return false
            }
        }
        interruptionID = interruption.map { session.history[$0].id }
        releases = session.history.prefix(interruption ?? session.history.count)
            .compactMap(FastPressFeedback.init)
            .filter { $0.key.position == position }
    }
}
