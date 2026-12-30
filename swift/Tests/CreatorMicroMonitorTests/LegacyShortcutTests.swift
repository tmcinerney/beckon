import AppActivation
import BeckonActions
import PadFileCompatibility
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class LegacyShortcutTests: XCTestCase {
    private let fields = ["bundleID": "sh.trav.voiceink", "path": "/Applications/VoiceInk.app",
                          "slot": "primary", "mode": "hybrid", "shortcut": "ctrl-option-cmd-d"]

    func testPreviousMicAssignmentsKeepTheirExplicitChordAndOneHeldGestureOffline() async throws {
        let adapter = HeldShortcutActions(savedID: LegacyShortcut.id, decode: LegacyShortcut.chord)
        for (shortcut, label) in [("ctrl-option-cmd-d", "⌃⌥⌘D"), ("ctrl-shift-cmd-d", "⌃⇧⌘D")] {
            var parameters = fields
            parameters["shortcut"] = shortcut
            let target = ActionReference(action: LegacyShortcut.id, parameters: parameters)
            let pin: [String: Any] = [
                "profile": 0, "layer": 2, "keys": [11, 12], "trigger": "hold",
                "layoutRevision": String(repeating: "1", count: 64),
                "target": ["action": "voiceink.shortcut", "parameters": parameters] as [String: Any]
            ]
            let original = try JSONSerialization.data(withJSONObject: pin)
            let value = try JSONDecoder().decode(KeyBinding.self, from: original)
            try value.validate()
            XCTAssertEqual(value.target, target)
            XCTAssertEqual(value.gesture, .hold)
            XCTAssertEqual(adapter.title(for: value.target), "Global · \(label)")
            XCTAssertEqual(adapter.descriptor.instructions(value.target)?.gesture, "While held")
            XCTAssertEqual(try JSONDecoder().decode(KeyBinding.self, from: JSONEncoder().encode(value)), value)
        }
    }

    func testInvalidLegacyFieldsCannotSupplyAnArbitraryGlobalShortcut() async {
        var incomplete = fields
        incomplete.removeValue(forKey: "mode")
        for invalid in [incomplete, fields.merging(["shortcut": "⌘J"]) { $1 },
                        fields.merging(["bundleID": "example.editor"]) { $1 },
                        fields.merging(["extra": "true"]) { $1 }] {
            XCTAssertNil(LegacyShortcut.chord(.init(action: LegacyShortcut.id, parameters: invalid)))
        }
        XCTAssertNil(LegacyShortcut.chord(.init(action: HeldShortcutActions.actionID, parameters: fields)))
    }
}
