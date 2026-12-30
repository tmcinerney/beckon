import CryptoKit
import Foundation

/// Profile positions in kb.pl are zero-based, layer positions one-based.
/// Stored IDs and display names are not wire positions.
package struct LayerPosition: Hashable, Sendable {
    package let profile: Int
    package let layer: Int

    package init(profile: Int, layer: Int) { self.profile = profile; self.layer = layer }
}

package struct PadBinding: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case smartAction, vendorIntegration, deviceMacro, deviceMapping
    }

    package let code: String
    package let name: String
    package let detail: String
    package let route: String?
    package let kind: Kind
    package let icon: String?
}

package struct PadLayer: Sendable {
    package let name: String
    package let profile: String
    package let keys: [PadBinding]
    package let encoderBindings: [[PadBinding]]
    package let stick: String
    package let sectors: [JoystickSector]
    package let lighting: PadSavedLighting
    fileprivate let nonGridRoutes: Set<String>

    package var dial: String {
        encoderBindings.first?.map(\.name).joined(separator: " · ") ?? "No saved assignments"
    }

    package func key(for route: String) -> Int? {
        guard !nonGridRoutes.contains(route) else { return nil }
        let matches = keys.indices.filter { keys[$0].route == route }
        return matches.count == 1 ? matches[0] + 1 : nil
    }
}

package enum AppLinkDiagnostic: Equatable, Sendable {
    case invalidIdentityTable
    case invalidReference(LayerPosition)
    case missingIdentity(LayerPosition)
    case duplicateLayerReference(profile: Int, id: Int)
    case duplicateIdentityID(Int)
    case ambiguousIdentity(bundleID: String)
}

package struct InputLayout: Sendable {
    package let profiles: [[PadLayer]]
    package let revision: String
    package let linkDiagnostics: [AppLinkDiagnostic]
    private let linkedApps: [Saved.LinkedApp]
    private let linkedAppLayers: [[Int: LayerPosition]]

    package subscript(position: LayerPosition) -> PadLayer? {
        guard profiles.indices.contains(position.profile), position.layer > 0,
              position.layer <= profiles[position.profile].count else { return nil }
        return profiles[position.profile][position.layer - 1]
    }

    package func linkedLayer(forBundleID bundleID: String, path: String?, profile: Int) -> LayerPosition? {
        guard !bundleID.isEmpty, linkedAppLayers.indices.contains(profile) else { return nil }
        let matches = linkedApps.filter { app in
            guard app.process == bundleID else { return false }
            // An unknown path cannot rule out other records for this bundle.
            guard let path, !path.isEmpty else { return true }
            return app.path == nil || app.path == path
        }
        guard matches.count == 1, let app = matches.first,
              app.path == nil || app.path == path,
              linkedApps.lazy.filter({ $0.id == app.id }).prefix(2).count == 1
        else { return nil }
        return linkedAppLayers[profile][app.id]
    }

    package func linkedApplicationName(at position: LayerPosition) -> String? {
        linkedApplication(at: position)?.name
    }

    func linkedApplication(at position: LayerPosition) -> LinkedApplication? {
        guard self[position] != nil,
              let id = linkedAppLayers[position.profile].first(where: { $0.value == position })?.key,
              let app = linkedApps.first(where: { $0.id == id }), !app.name.isEmpty,
              linkedLayer(forBundleID: app.process, path: app.path, profile: position.profile) == position
        else { return nil }
        return LinkedApplication(name: app.name, bundleID: app.process, path: app.path)
    }

    /// An icon is an optional identifier, never a URL or a path to load.
    /// Future or malformed icon metadata must not invalidate a usable keymap.
    private struct SavedIcon: Decodable {
        let id: String?

        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let value = try? box.decode(String.self), value.utf8.count <= 96,
               value.hasPrefix("icon-"), value.utf8.allSatisfy({
                   (97...122).contains($0) || (48...57).contains($0) || $0 == 45
               }) {
                id = value
            } else {
                id = nil
            }
        }
    }

    // Imported command bodies, macros and URLs stay inert.
    private struct Saved: Decodable {
        struct NamedAction: Decodable {
            let id: Int
            let name: String?
            let icon: SavedIcon?
        }
        struct Profile: Decodable { let name: String?; let layers: [Layer] }
        struct Layer: Decodable {
            enum Link { case none, identity(Int), invalid }

            let name: String
            let layout: Matrix
            let link: Link
            let lighting: PadSavedLighting

            private enum CodingKeys: String, CodingKey { case name, layout, linkedAppId, lights }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                name = try values.decode(String.self, forKey: .name)
                layout = try values.decode(Matrix.self, forKey: .layout)
                lighting = (try? values.decode(PadSavedLighting.self, forKey: .lights)) ?? .unknown
                do {
                    if let id = try values.decodeIfPresent(Int.self, forKey: .linkedAppId) {
                        link = id >= 0 ? .identity(id) : .invalid
                    } else {
                        link = .none
                    }
                } catch {
                    link = .invalid
                }
            }
        }
        struct LinkedApp: Decodable, Sendable {
            let id: Int
            let name: String
            let process: String
            let path: String?

            private enum CodingKeys: String, CodingKey { case id, name, process, path }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try values.decode(Int.self, forKey: .id)
                name = try values.decode(String.self, forKey: .name)
                process = try values.decode(String.self, forKey: .process)
                let savedPath = try values.decodeIfPresent(String.self, forKey: .path)
                path = savedPath?.isEmpty == false ? savedPath : nil
                guard id >= 0, !process.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Problem.invalid
                }
            }
        }
        struct Matrix: Decodable {
            struct Stick: Decodable {
                let type: String?
                let sectors: ControlCodes?
                let radial: [SavedSector]

                private enum CodingKeys: String, CodingKey { case type, sectors }

                init(from decoder: Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    type = try? values.decode(String.self, forKey: .type)
                    sectors = try? values.decode(ControlCodes.self, forKey: .sectors)
                    radial = type == "RADIAL" ? (try? values.decode([SavedSector].self, forKey: .sectors)) ?? [] : []
                }
            }

            /// Follow only mapping fields inside the encoder positions and joystick sectors.
            struct ControlCodes: Decodable {
                let codes: [String]

                private enum Field: String, CodingKey {
                    case k, binding, bindings, code, codes, key, keys, keycode, keycodes, keyCode, keyCodes
                    case mapping, mappings, press, click, clockwise, counterclockwise, cw, ccw
                    case up, down, left, right, north, south, east, west, northeast, northwest, southeast, southwest
                }

                init(from decoder: Decoder) throws {
                    let value = try decoder.singleValueContainer()
                    if let code = try? value.decode(String.self) {
                        codes = [code]
                    } else if let entries = try? value.decode([Self].self) {
                        codes = entries.flatMap(\.codes)
                    } else if let fields = try? decoder.container(keyedBy: Field.self) {
                        codes = fields.allKeys.flatMap { (try? fields.decode(Self.self, forKey: $0))?.codes ?? [] }
                    } else {
                        codes = []
                    }
                }
            }

            let keymap: [[String]]
            let encoders: [[String]]
            let joystick: Stick?
            let encoderCodes: [String]

            private enum CodingKeys: String, CodingKey { case keymap, encoders, joystick }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                keymap = try values.decode([[String]].self, forKey: .keymap)
                encoders = (try? values.decode([[String]].self, forKey: .encoders)) ?? []
                joystick = try? values.decode(Stick.self, forKey: .joystick)
                encoderCodes = (try? values.decode(ControlCodes.self, forKey: .encoders))?.codes ?? []
            }
        }
        let profiles: [Profile]
        let macros: [NamedAction]?
        let multiActions: [NamedAction]?
        let linkedApps: [LinkedApp]
        let invalidIdentityTable: Bool

        private enum CodingKeys: String, CodingKey { case profiles, macros, multiActions, linkedApps }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            profiles = try values.decode([Profile].self, forKey: .profiles)
            macros = try values.decodeIfPresent([NamedAction].self, forKey: .macros)
            multiActions = try values.decodeIfPresent([NamedAction].self, forKey: .multiActions)
            // A partial identity table could hide duplicates. Use links only when it decodes in full.
            do {
                linkedApps = try values.decodeIfPresent([LinkedApp].self, forKey: .linkedApps) ?? []
                invalidIdentityTable = false
            } catch {
                linkedApps = []
                invalidIdentityTable = true
            }
        }
    }

    private static func resolveLinks(in map: Saved) -> ([[Int: LayerPosition]], [AppLinkDiagnostic]) {
        var diagnostics: [AppLinkDiagnostic] = map.invalidIdentityTable ? [.invalidIdentityTable] : []
        let appsByID = Dictionary(grouping: map.linkedApps, by: \.id)
        let appsByBundle = Dictionary(grouping: map.linkedApps, by: \.process)
        for id in appsByID.keys.sorted() where (appsByID[id]?.count ?? 0) > 1 {
            diagnostics.append(.duplicateIdentityID(id))
        }
        for bundle in appsByBundle.keys.sorted() {
            guard let apps = appsByBundle[bundle], apps.count > 1 else { continue }
            let paths = apps.compactMap(\.path)
            if paths.count != apps.count || Set(paths).count != apps.count {
                diagnostics.append(.ambiguousIdentity(bundleID: bundle))
            }
        }

        let layers = map.profiles.enumerated().map { profile, saved -> [Int: LayerPosition] in
            var positions: [Int: [LayerPosition]] = [:]
            var invalidReference = false
            for (index, layer) in saved.layers.enumerated() {
                let position = LayerPosition(profile: profile, layer: index + 1)
                switch layer.link {
                case .identity(let id):
                    positions[id, default: []].append(position)
                    if !map.invalidIdentityTable, appsByID[id] == nil {
                        diagnostics.append(.missingIdentity(position))
                    }
                case .invalid:
                    invalidReference = true
                    diagnostics.append(.invalidReference(position))
                case .none:
                    break
                }
            }
            var resolved: [Int: LayerPosition] = [:]
            for id in positions.keys.sorted() {
                guard let references = positions[id] else { continue }
                if references.count != 1 {
                    diagnostics.append(.duplicateLayerReference(profile: profile, id: id))
                } else if appsByID[id]?.count == 1 {
                    resolved[id] = references.first
                }
            }
            // An unreadable reference could conceal a second target in the same profile.
            return invalidReference ? [:] : resolved
        }
        return (layers, diagnostics)
    }

    private struct Actions: Decodable {
        struct Action: Decodable {
            struct Payload: Decodable {
                let id: String?
                let appName: String?

                private enum Field: String, CodingKey { case id, name }

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: Field.self)
                    id = try fields.decodeIfPresent(String.self, forKey: .id)
                    // Other step types need not use a string for this optional label.
                    appName = try? fields.decode(String.self, forKey: .name)
                }
            }
            let name: String?
            let icon: SavedIcon?
            let type: String
            let payload: Payload?

            var displayName: String {
                if type == "APP_STEP", let app = payload?.appName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !app.isEmpty, app.count <= 120, app.rangeOfCharacter(from: .controlCharacters) == nil {
                    return "Open \(app)"
                }
                return name ?? "Smart Action"
            }
        }
        let smartActions: [String: Action]
    }

    package enum Problem: Error, Equatable {
        case missing, ambiguous, invalid, changed
    }

    package init(keymap: Data, actions: Data) throws {
        let decoder = JSONDecoder()
        let map = try decoder.decode(Saved.self, from: keymap)
        let smart = try decoder.decode(Actions.self, from: actions).smartActions
        var digest = SHA256()
        for document in [keymap, actions] {
            var length = UInt64(document.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: document)
        }
        revision = digest.finalize().map { String(format: "%02x", $0) }.joined()
        linkedApps = map.linkedApps
        (linkedAppLayers, linkDiagnostics) = Self.resolveLinks(in: map)
        var named = [String: Saved.NamedAction]()
        for (prefix, list) in [("KA_A", map.macros), ("KA_M", map.multiActions)] {
            for item in list ?? [] {
                let code = prefix + String(item.id)
                guard named[code] == nil else { throw Problem.invalid }
                named[code] = item
            }
        }
        func binding(_ code: String) -> PadBinding {
            if code.hasPrefix("KA_A"), let id = UInt(code.dropFirst(4)), code == "KA_A\(id)" {
                return PadBinding(code: code, name: named[code]?.name ?? "Device macro", detail: "Device macro",
                                  route: nil, kind: .deviceMacro, icon: named[code]?.icon?.id)
            }
            if let action = smart[code] {
                let api = action.type == "API" ? action.payload?.id : nil
                return PadBinding(code: code, name: action.displayName,
                                  detail: api ?? "Smart Action",
                                  route: api?.isEmpty == false && code.hasPrefix("SA_") ? code : nil,
                                  kind: .smartAction, icon: action.icon?.id)
            }
            if code.hasPrefix("KV_OAI_") {
                return PadBinding(code: code, name: "Vendor key", detail: String(code.dropFirst(7)),
                                  route: code, kind: .vendorIntegration, icon: nil)
            }
            return PadBinding(code: code, name: named[code]?.name ?? code, detail: "Device mapping",
                              route: nil, kind: .deviceMapping, icon: named[code]?.icon?.id)
        }
        guard !map.profiles.isEmpty else { throw Problem.invalid }
        profiles = try map.profiles.enumerated().map { index, profile in
            guard !profile.layers.isEmpty else { throw Problem.invalid }
            return try profile.layers.map { layer in
                let grid = layer.layout
                guard KeypadGeometry.matchesKeymap(grid.keymap) else { throw Problem.invalid }
                let codes = grid.encoderCodes + (grid.joystick?.sectors?.codes ?? [])
                let nonGridRoutes = Set(codes.lazy.compactMap { binding($0).route })
                return PadLayer(name: layer.name, profile: profile.name ?? "Profile \(index + 1)",
                                keys: grid.keymap.flatMap { $0 }.map(binding),
                                encoderBindings: grid.encoders.map { $0.map(binding) },
                                stick: grid.joystick?.type?.capitalized ?? "No saved mode",
                                sectors: grid.joystick?.radial.map { $0.resolve(binding) } ?? [],
                                lighting: layer.lighting,
                                nonGridRoutes: nonGridRoutes)
            }
        }
    }
}
