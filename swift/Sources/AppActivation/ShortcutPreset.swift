import BeckonActions
import Darwin
import Foundation

/// Data imported by the user, copied into local settings. No paths, URLs,
/// scripts, launch instructions, output devices, or dynamic code.
package struct ShortcutPreset: Codable, Equatable, Sendable, Identifiable {
    package struct Item: Codable, Equatable, Sendable {
        package let title: String
        package let shortcut: String
    }

    package let version: Int
    package let id: ActionID
    package let name: String
    package let bundleID: String
    package let actions: [Item]

    package static let byteLimit = 16_384
    package enum Problem: LocalizedError {
        case malformed, unsupported, invalid, tooLarge

        package var errorDescription: String? {
            switch self {
            case .malformed: "Choose a Beckon shortcut preset with only the documented JSON fields."
            case .unsupported: "This version of Beckon reads version 1 shortcut presets."
            case .invalid: "Check preset names, app ID and shortcuts. Use a distinct supported shortcut for each action."
            case .tooLarge: "Choose a local JSON file of at most 16 KB."
            }
        }
    }

    package static func loadFile(_ url: URL) async throws -> Self {
        guard url.isFileURL else { throw Problem.malformed }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Problem.malformed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Problem.malformed }
        guard info.st_size <= byteLimit else { throw Problem.tooLarge }
        return try read(file.read(upToCount: byteLimit + 1) ?? Data())
    }

    package static func read(_ data: Data) throws -> Self {
        guard data.count <= byteLimit else { throw Problem.tooLarge }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == ["version", "id", "name", "bundleID", "actions"],
              let items = root["actions"] as? [[String: Any]],
              items.allSatisfy({ Set($0.keys) == ["title", "shortcut"] }),
              let preset = try? JSONDecoder().decode(Self.self, from: data) else { throw Problem.malformed }
        guard preset.version == 1 else { throw Problem.unsupported }
        guard preset.isValid else { throw Problem.invalid }
        return preset
    }

    package var isValid: Bool {
        func label(_ value: String) -> Bool {
            (1...64).contains(value.utf8.count) && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) &&
                $0.properties.generalCategory != .lineSeparator && $0.properties.generalCategory != .paragraphSeparator }
        }
        return version == 1 && id.rawValue.hasPrefix("preset.") && id.rawValue.split(separator: ".").count >= 3 &&
            label(name) && bundleID.utf8.count <= 180 &&
            bundleID.wholeMatch(of: /[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/) != nil &&
            (1...16).contains(actions.count) && Set(actions.map(\.shortcut)).count == actions.count &&
            Set(actions.map(\.title)).count == actions.count &&
            actions.allSatisfy { label($0.title) && ShortcutChord.allowed[$0.shortcut] != nil }
    }

    package var integration: Integration {
        Integration(id: id, name: name, summary: "\(bundleID) · \(actions.count) app shortcuts", actions: [id]) {
            [PresetActions(preset: self, focus: FocusAppActions(), shortcuts: ShortcutActions())]
        }
    }
}

/// Materialize each suggestion through the same checks as the shortcut recorder.
/// Saved references include the reviewed app path, bundle ID and actual chord.
/// Changing a file, restarting another copy, or renaming a row cannot retarget a key.
@MainActor
struct PresetActions: ActionProvider {
    let preset: ShortcutPreset
    let focus: FocusAppActions
    let shortcuts: ShortcutActions

    var descriptor: ActionDescriptor {
        ActionDescriptor(id: preset.id, name: preset.name + " · Preset",
                         disclosure: "Preset for \(preset.bundleID). \(shortcuts.disclosure)",
                         emptyMessage: "Open one copy of \(preset.bundleID) and refresh.",
                         failuresAreTargetSpecific: true, setup: shortcuts.descriptor.setup)
    }

    func title(for target: ActionReference) -> String? {
        guard target.action == preset.id, target.parameters["bundleID"] == preset.bundleID,
              let item = preset.actions.first(where: { $0.shortcut == target.parameters["shortcut"] }),
              let actual = shortcuts.title(for: .init(action: shortcuts.id, parameters: target.parameters))
        else { return nil }
        return "\(item.title) · \(actual)"
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        guard preset.isValid else { throw ShortcutPreset.Problem.invalid }
        guard let app = focus.candidates().compactMap({ focus.reference(for: $0) })
            .first(where: { $0.parameters["bundleID"] == preset.bundleID }) else { return [] }
        let requests = preset.actions.map { item in
            var parameters = app.parameters
            parameters["shortcut"] = item.shortcut
            return ActionReference(action: shortcuts.id, parameters: parameters)
        }
        let options = try await shortcuts.discover(for: Set(requests))
        return requests.compactMap { request in
            guard let option = options.first(where: { $0.id == request }),
                  case .tap(let perform) = option.operation else { return nil }
            let actual = option.choice
            return AvailableAction(id: .init(action: preset.id, parameters: request.parameters),
                                   detail: "\(preset.bundleID) · \(actual.detail)", state: actual.state,
                                   help: actual.help, disabledReason: actual.disabledReason, perform: perform)
        }
    }
}
