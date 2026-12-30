import Foundation

package enum InputCache {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/input/devices", isDirectory: true)

    /// Match a known serial. For a pad that omits it, only a single saved layout can be previewed.
    static func directory(in root: URL, serial: String?, product: Int?) throws -> URL {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )) ?? []
        let models = [(product: 0x8297, prefix: "serial-creator_micro_v2-"),
                      (product: 0x8298, prefix: "serial-creator_micro_v2_pro-")]
        let candidates = entries.compactMap { url -> (url: URL, serial: String)? in
            let name = url.lastPathComponent.lowercased()
            guard let model = models.first(where: { name.hasPrefix($0.prefix) }),
                  product == nil || product == model.product else { return nil }
            // A serial may contain hyphens. Only the model prefix is a delimiter.
            let identity = String(name.dropFirst(model.prefix.count))
            guard !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true else { return nil }
            return (url, identity)
        }
        guard !candidates.isEmpty else { throw InputLayout.Problem.missing }
        if let serial, !serial.isEmpty {
            let match = candidates.filter { $0.serial == serial.lowercased() }
            if match.count == 1 { return match[0].url }
            throw InputLayout.Problem.ambiguous
        }
        guard candidates.count == 1 else { throw InputLayout.Problem.ambiguous }
        return candidates[0].url
    }

    static func load(in directory: URL) throws -> InputLayout {
        func read(_ name: String) throws -> Data {
            let url = directory.appendingPathComponent(name)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 4_194_304 else { throw InputLayout.Problem.invalid }
            return try Data(contentsOf: url)
        }
        let keys = try read("keymap.json")
        let actions = try read("smart_actions.json")
        let layout = try InputLayout(keymap: keys, actions: actions)
        guard keys == (try read("keymap.json")), actions == (try read("smart_actions.json"))
        else { throw InputLayout.Problem.changed }
        return layout
    }

    /// A disconnected preview is safe only when there is exactly one saved Micro.
    package static func offlinePreview(in directory: URL? = nil) async -> Result<InputLayout, InputLayout.Problem> {
        do {
            return .success(try load(in: self.directory(in: directory ?? root, serial: nil, product: nil)))
        } catch let error as InputLayout.Problem {
            return .failure(error)
        } catch {
            return .failure(.invalid)
        }
    }

    static func current(serial: String?, product: Int?) throws -> InputLayout {
        try load(in: directory(in: root, serial: serial, product: product))
    }
}
