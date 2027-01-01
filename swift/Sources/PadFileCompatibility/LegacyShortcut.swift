import BeckonActions

/// Decode only the two explicit recording chords saved by the earlier preview.
/// The original document stays portable. App preferences and mode are irrelevant.
package enum LegacyShortcut {
    package static let id = ActionID(rawValue: "voiceink.shortcut")!

    package static func chord(_ reference: ActionReference) -> String? {
        let fields = reference.parameters
        guard reference.action == id, reference.isValid, fields.count == 5,
              let bundle = fields["bundleID"], ["sh.trav.voiceink", "com.prakashjoshipax.VoiceInk"].contains(bundle),
              fields["path"]?.hasPrefix("/") == true, fields["slot"] != nil, fields["mode"] != nil else { return nil }
        switch fields["shortcut"] {
        case "ctrl-option-cmd-d": return "⌃⌥⌘D"
        case "ctrl-shift-cmd-d": return "⌃⇧⌘D"
        default: return nil
        }
    }
}
