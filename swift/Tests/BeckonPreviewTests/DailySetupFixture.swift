import AppKit
import AppActivation
import BeckonActions
import RexFocus
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

/// Synthetic Input cache with two existing pins, a wide API mic, a
/// repeated route on another layer and no real app or machine identifiers.
@MainActor
final class DailySetupFixture {
    static let layer = LayerPosition(profile: 0, layer: 2)
    static let mic = PhysicalKey(position: layer, number: 11)
    let base: PreviewFixture
    let layout: InputLayout
    let rex: PreviewRex
    let voice = FixtureVoice()
    var monitor: PadMonitor { base.monitor }

    init(rex: PreviewRex = PreviewRex(), micLayers: Set<Int> = [2]) async throws {
        self.rex = rex
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        base = try PreviewFixture(rex: rex, otherProviders: [voice, FixtureFocus(), FixtureShortcuts()])
        layout = try Self.makeLayout(micLayers: micLayers)
        var saved = PadPreferences.initial
        saved.setFollowing(true, layout: layout)
        saved.setFocusing(true, layout: layout)
        for i in 0..<2 {
            XCTAssertTrue(saved.bind(rex.destinations[i].reference,
                                     to: .init(position: Self.layer, number: i + 1), in: layout))
        }
        _ = try base.store.save(saved, replacing: base.store.load())
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(Self.layer), 0, .ready, false))
    }

    func choices() async throws -> [ActionGroup] {
        try await monitor.bindings.discover(resolving: monitor.preferences.bindings)
    }

    func remove() { base.remove() }

    static func makeLayout(layerName: String = "Rex", duplicate: Bool = false, firstMic: Bool = false,
                           micLayers: Set<Int> = [2]) throws -> InputLayout {
        let icons = [firstMic ? "microphone" : "1", "2", "3", "4", "5", "6", "microphone", "microphone"]
        let actions: [String: Any] = Dictionary(uniqueKeysWithValues: icons.enumerated().map { i, icon in
            let name = i < 6 ? "Agent \(i + 1)" : (i == 6 ? "Mic left" : "Mic right")
            let action: [String: Any] = ["type": "API", "name": name, "icon": "icon-\(icon)-solid",
                                         "payload": ["id": name.lowercased().replacingOccurrences(of: " ", with: "-")]]
            return ("SA_\(17 + i)", action)
        })
        let actionData = try JSONSerialization.data(withJSONObject: ["smartActions": actions], options: .sortedKeys)
        let labels = ["Home", "Search", "Full width", "Escape", "Send"]
        let macros: [[String: Any]] = ["house", "searchengin", "expand", "circle-xmark", "paper-plane"].enumerated().map {
            ["id": $0.offset, "name": labels[$0.offset], "icon": "icon-\($0.element)-regular"]
        }
        let names = ["Home", layerName, "Editor", "Notes", "Chat"]
        let layers: [[String: Any]] = names.enumerated().map { index, name in
            let wide = micLayers.contains(index + 1) ? ["SA_23", duplicate ? "SA_17" : "SA_24"] : ["KC_NONE", "KC_NONE"]
            let grid = [["SA_17", "SA_18"], ["SA_19", "SA_20", "SA_21", "SA_22"],
                        ["KA_A0", "KA_A1", "KA_A2", "KA_A3"], wide + ["KA_A4"]]
            let ring = [0x8970ff, 0xff317c, 0xff8a2a, 0x33dfe3, 0x22ad87][index]
            var layer: [String: Any] = ["name": name, "layout": ["keymap": grid], "lights": [
                "backlight": ["effect": "solid", "color": 0x7a42eb, "brightness": 0.45],
                "underglow": ["effect": "solid", "color": ring, "brightness": 0.8]]]
            if index > 0 { layer["linkedAppId"] = index }
            return layer
        }
        let links: [[String: Any]] = names.enumerated().dropFirst().map {
            ["id": $0.offset, "name": $0.element, "process": "fixture.app\($0.offset)"]
        }
        let map: [String: Any] = ["macros": macros, "linkedApps": links,
                                  "profiles": [["name": "Default", "layers": layers]]]
        return try InputLayout(keymap: JSONSerialization.data(withJSONObject: map, options: .sortedKeys),
                               actions: actionData)
    }
}

@MainActor
final class FixtureVoice: ActionProvider {
    nonisolated static let actionID = ActionID(rawValue: "fixture.dictate")!
    nonisolated static let prompts = [
        "pushToTalk": HoldInstructions(gesture: "Hold", guidance: "Hold to talk, then release."),
        "hybrid": HoldInstructions(gesture: "Tap or hold", guidance: "Tap to toggle or hold to talk."),
        "toggle": HoldInstructions(gesture: "Tap", guidance: "Tap to begin and again to finish."),
        "doubleTap": HoldInstructions(gesture: "Tap twice", guidance: "Tap twice to begin.")
    ]
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage, trigger: .hold, role: .dictation,
              setup: .init(usesKeystrokes: true, appName: name),
              instructions: { Self.prompts[$0.parameters["example"] ?? ""] })
    }
    let id = FixtureVoice.actionID
    let name = "Talker"
    let disclosure = "Sends a shortcut across the Mac. Check Talker for recording status."
    let emptyMessage = "No matching shortcut."
    var count = 1
    var blocked: String?
    var failAtPress = false
    var reminder: String?
    var mode = "pushToTalk"
    var events = [String]()

    func title(for target: ActionReference) -> String? {
        guard target.action == id, let example = target.parameters["example"], let prompt = Self.prompts[example] else { return nil }
        return name + " · " + (example == "pushToTalk" ? "Hold to talk" : prompt.gesture)
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        ["primary", "secondary"].prefix(count).map { slot in
            let ref = ActionReference(action: id, parameters: ["slot": slot, "example": mode])
            return AvailableAction(id: ref, detail: "⌃⌥⌘D · \(slot.capitalized)",
                                   state: blocked == nil ? "Can send" : "Setup", help: disclosure,
                                   disabledReason: blocked, releaseReminder: reminder, beginHold: {
                if self.failAtPress { throw FixtureShortcutError() }
                self.events.append("down")
                return { self.events.append("up") }
            })
        }
    }
}

private struct FixtureShortcutError: LocalizedError {
    var errorDescription: String? { "Open Talker and review the shortcut." }
}

@MainActor
private struct FixtureFocus: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage)
    }
    let id = FocusAppActions.actionID
    let name = "Focus running app"
    let disclosure = "Use a fixture target."
    let emptyMessage = "No apps running."
    func title(for target: ActionReference) -> String? { FocusAppActions().title(for: target) }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        ["Editor", "Notes"].map { app in
            let ref = ActionReference(action: id, parameters: ["bundleID": "test.\(app)", "path": "/Test/\(app).app"])
            return AvailableAction(id: ref, detail: "/Test/\(app).app", state: "Open", help: name) {
                XCTFail("Unexpected app request")
                return .completed
            }
        }
    }
}

@MainActor
private struct FixtureShortcuts: ActionProvider {
    var descriptor: ActionDescriptor {
        .init(id: id, name: name, disclosure: disclosure, emptyMessage: emptyMessage,
              setup: .init(usesKeystrokes: true))
    }
    let id = ShortcutActions.actionID
    let name = "App shortcut"
    let disclosure = "Use a test shortcut."
    let emptyMessage = ""
    func title(for target: ActionReference) -> String? { nil }
    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] { [] }
}
