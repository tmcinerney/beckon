import Darwin
import Foundation

/// A user-selected copy of Beckon preferences, separate from Input layouts.
package enum SettingsBackup {
    private static let limit = 256 * 1024

    package enum Problem: LocalizedError, Equatable {
        case location, occupied, regularFile, tooLarge, changedFile, layoutChanged, draftChanged, unavailable

        package var errorDescription: String? {
            switch self {
            case .location: "Choose a backup location outside Input and the active preferences file."
            case .occupied: "Choose a new backup filename. A file already exists at that location."
            case .regularFile: "Choose a regular JSON file in a folder without symbolic links."
            case .tooLarge: "The preferences backup exceeds 256 KiB."
            case .changedFile: "The backup changed while it was being read. Choose the file again."
            case .layoutChanged: "The backup’s bindings or layer settings need the matching Input layout."
            case .draftChanged: "The draft or Input layout changed. Review the backup again."
            case .unavailable: "Couldn’t read or write the selected backup."
            }
        }
    }

    package struct Changes: Sendable {
        package let addedPins: Int
        package let removedPins: Int
        package let changedPins: Int
        package let profileCount: Int
        package let layerCount: Int
        package let previousCaps: Int
        package let restoredCaps: Int
        package let changesWideCaps: Bool
        package let changesAppLinking: Bool
        package let changesLighting: Bool

        fileprivate init(from old: PadPreferences, to new: PadPreferences) {
            let before = Dictionary(old.bindings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let after = Dictionary(new.bindings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let beforeKeys = Set(before.keys)
            let afterKeys = Set(after.keys)
            let added = afterKeys.subtracting(beforeKeys)
            let removed = beforeKeys.subtracting(afterKeys)
            let changed = beforeKeys.intersection(afterKeys).filter { before[$0] != after[$0] }
            addedPins = added.count
            removedPins = removed.count
            changedPins = changed.count
            let layers = Set(added.union(removed).union(changed).map(\.position))
            layerCount = layers.count
            profileCount = Set(layers.map(\.profile)).count
            previousCaps = old.caps.count
            restoredCaps = new.caps.count
            changesWideCaps = old.caps != new.caps
            changesAppLinking = old.followApplications != new.followApplications ||
                old.focusLinkedApplications != new.focusLinkedApplications || old.layerFocusDelay != new.layerFocusDelay ||
                old.linkOverrides != new.linkOverrides
            changesLighting = old.bluetoothGlow != new.bluetoothGlow || old.usbGlow != new.usbGlow ||
                old.bluetoothKeyLighting != new.bluetoothKeyLighting || old.usbKeyLighting != new.usbKeyLighting
        }
    }

    package struct Restore: Sendable {
        package let changes: Changes
        private let preferences: PadPreferences
        private let original: PadPreferences
        private let layoutRevision: String?

        fileprivate init(_ preferences: PadPreferences, replacing original: PadPreferences, layout: InputLayout?) throws {
            if preferences.layoutRevision != nil || preferences.hasLayerSettings || !preferences.bindings.isEmpty {
                guard let layout, !preferences.needsReview(for: layout),
                      preferences.bindings.allSatisfy({ $0.matches(layout) }) else { throw Problem.layoutChanged }
                if let revision = preferences.layoutRevision, revision != layout.revision { throw Problem.layoutChanged }
            }
            self.preferences = preferences
            self.original = original
            self.layoutRevision = layout?.revision
            self.changes = Changes(from: original, to: preferences)
        }

        package func replacement(for draft: PadPreferences, layout: InputLayout?) throws -> PadPreferences {
            guard draft == original, layout?.revision == layoutRevision else { throw Problem.draftChanged }
            return preferences
        }
    }

    package static func export(_ preferences: PadPreferences, to url: URL, protecting settingsURL: URL) throws {
        let path = url.standardizedFileURL.path.lowercased()
        let input = InputCache.root.standardizedFileURL.path.lowercased()
        guard url.isFileURL, path != settingsURL.standardizedFileURL.path.lowercased(),
              path != input, !path.hasPrefix(input + "/") else { throw Problem.location }
        guard (preferences.layoutRevision?.utf8.count ?? 0) <= limit else { throw Problem.tooLarge }
        try preferences.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(PadPreferenceDocument(preferences))
        data.append(0x0a)
        guard data.count <= limit else { throw Problem.tooLarge }

        let (parent, name) = try openParent(of: url)
        defer { close(parent) }
        let temporary = ".beckon-backup-\(UUID().uuidString).tmp"
        let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem.unavailable }
        defer {
            close(fd)
            unlinkat(parent, temporary, 0)
        }
        guard fchmod(fd, 0o600) == 0 else { throw Problem.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Problem.occupied : Problem.unavailable
        }
    }

    package static func prepareRestore(from url: URL, replacing draft: PadPreferences,
                                      layout: InputLayout?) throws -> Restore {
        let (parent, name) = try openParent(of: url)
        defer { close(parent) }
        let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem.regularFile }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Problem.regularFile }
        let before = EntryRevision(info)
        guard before.size <= limit else { throw Problem.tooLarge }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65_536, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw Problem.tooLarge }
        }
        guard fstat(fd, &info) == 0, EntryRevision(info) == before, data.count == before.size else {
            throw Problem.changedFile
        }
        let preferences = try PadPreferenceDocument.decode(data)
        return try Restore(preferences, replacing: draft, layout: layout)
    }

    private static func openParent(of target: URL) throws -> (Int32, String) {
        // Walk the literal filesystem path. Foundation's standardization can
        // replace `/private/var` with the `/var` symlink on macOS.
        let path = target.path(percentEncoded: false)
        let components = path.split(separator: "/")
        guard target.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
              let name = components.last, !components.contains("."), !components.contains("..")
        else { throw Problem.location }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var directory = open("/", flags)
        guard directory >= 0 else { throw Problem.unavailable }
        for component in components.dropLast() {
            let next = openat(directory, String(component), flags)
            close(directory)
            guard next >= 0 else { throw Problem.regularFile }
            directory = next
        }
        return (directory, String(name))
    }
}
