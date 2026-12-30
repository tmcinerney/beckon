import AppActivation
import SwiftUI
import CreatorMicroMonitor

@MainActor
struct AppLinkingSettings: View {
    @ObservedObject var monitor: PadMonitor
    @Binding var preferences: PadPreferences
    @Binding var pendingReview: MappingReview?
    let canEditPreferences: Bool
    let revert: RevertSettingsChanges

    private var layout: InputLayout? { monitor.session.layout }
    private var orderReview: LayerOrderReview { LayerOrderReview(monitor: monitor, preferences: preferences) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView { editor }.accessibilityRepresentation { editor }
            Divider()
            HStack {
                revert
                Spacer()
                if preferences.hasCustomLinks {
                    Button("Use Input links") {
                        preferences.useInputLinks()
                        pendingReview = nil
                    }.disabled(!canEditPreferences)
                }
                if preferences.needsReview(for: layout) {
                    Button("Reset layer settings") {
                        preferences.clearLayerSettings()
                        pendingReview = nil
                    }
                    .disabled(!canEditPreferences)
                    .help("Turn off linking and lighting overrides in this draft and restore Input’s links. Keep keys and bindings.")
                }
            }.controlSize(.small)
        }
    }

    private var editor: some View {
        HStack(alignment: .top, spacing: 16) {
            directions.frame(width: 246, alignment: .leading)
            mappingReview
        }
        .padding(3)
    }

    private var directions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Switching behavior").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Applies across all layers on this Mac.").font(.callout).foregroundStyle(.secondary)
            direction("App to layer", detail: "Switch layers when a linked app comes forward.", followsApp: true)
            direction("Layer to app", detail: "Focus the running app when you change layers.", followsApp: false)
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("Focus delay").font(.headline)
                Picker("Layer focus delay", selection: $preferences.layerFocusDelay) {
                    Text("250 ms").tag(LayerFocusDelay.quick)
                    Text("600 ms").tag(LayerFocusDelay.standard)
                    Text("1 s").tag(LayerFocusDelay.relaxed)
                }
                .labelsHidden().pickerStyle(.segmented)
                .disabled(!canEditPreferences || !preferences.focusLinkedApplications)
                Text("Wait after the last step. Switch pad focuses the linked app immediately.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("Linking pauses during edits and key tests. Browsing layers leaves it running.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var mappingReview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Layer order").font(.headline).accessibilityAddTraits(.isHeader)
            if preferences.needsReview(for: layout) {
                Label(preferences.staleLayerSettingsMessage, systemImage: "exclamationmark.triangle")
            } else if let layout, case .available(let review) = orderReview {
                linkedLayers(layout, profile: review.position.profile)
                Toggle("I checked this layer order against the pad", isOn: Binding(
                    get: { pendingReview == review },
                    set: { pendingReview = $0 ? review : nil }
                )).toggleStyle(.checkbox)
                    .help("Save to confirm this profile for the current connection.")
            } else if let guidance = orderReview.guidance {
                Text(guidance).foregroundStyle(.secondary)
            } else if monitor.mappingConfirmed && preferences.hasSameLinks(as: monitor.preferences) {
                Label("Layer order confirmed for this connection", systemImage: "checkmark.circle")
            } else if layout == nil {
                Text("Connect the pad to review the layer order.").foregroundStyle(.secondary)
            } else {
                Text("Enable app switching or pad lighting to review the active profile’s layer order.")
                    .foregroundStyle(.secondary)
            }
            if let layout {
                ForEach(linkWarnings(layout), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("To choose a linked app, select its layer on the pad preview and open the Layer inspector.")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func direction(_ title: String, detail: String, followsApp: Bool) -> some View {
        let enabled = followsApp ? preferences.followApplications : preferences.focusLinkedApplications
        let toggle = Binding(get: { enabled }, set: { on in
            if followsApp { preferences.setFollowing(on, layout: layout) }
            else { preferences.setFocusing(on, layout: layout) }
            if !preferences.hasActiveLayerSettings { pendingReview = nil }
        })
        return Toggle(isOn: toggle) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel(title).accessibilityHint(detail)
        .disabled(!canEditPreferences || (!enabled && (layout == nil || preferences.needsReview(for: layout))))
    }

    private func linkedLayers(_ layout: InputLayout, profile: Int) -> some View {
        let links = LayerAppLinks(layout, profile: profile, preferences: preferences)
        return VStack(alignment: .leading, spacing: 7) {
            if let first = layout.profiles[profile].first {
                HStack {
                    Text(first.profile).fontWeight(.semibold)
                    Spacer()
                    if let active = monitor.session.active, profile == active.profile {
                        Text("On pad \(active.layer)").foregroundStyle(.secondary)
                    }
                }
                Divider()
            }
            ForEach(layout.profiles[profile].indices, id: \.self) { index in
                let position = LayerPosition(profile: profile, layer: index + 1)
                let layer = layout.profiles[profile][index]
                HStack(spacing: 7) {
                    LayerMarker(layer: layer)
                    Text("\(position.layer) · \(layer.name)")
                    Spacer()
                    Text(links.name(at: position) ?? (links.conflicts.contains(position) ? "Duplicate link" : "No linked app"))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func linkWarnings(_ layout: InputLayout) -> [String] {
        var warnings: [String] = []
        if layout.linkDiagnostics.contains(where: {
            switch $0 {
            case .invalidIdentityTable, .invalidReference, .missingIdentity: return true
            default: return false
            }
        }) {
            warnings.append("Missing Input links are skipped. Open the Layer inspector to replace one.")
        }
        if layout.linkDiagnostics.contains(where: {
            switch $0 {
            case .duplicateLayerReference, .duplicateIdentityID, .ambiguousIdentity: return true
            default: return false
            }
        }) {
            warnings.append("Duplicate Input links are skipped. Open the Layer inspector to choose a local app.")
        }
        return warnings
    }
}

@MainActor
struct LayerAppLinkEditor: View {
    @ObservedObject var monitor: PadMonitor
    let position: LayerPosition
    @Binding var preferences: PadPreferences
    let editable: Bool
    let reviewsOnSave: Bool

    @State private var apps: [RunningAppOption] = []
    @State private var refresh = 0

    var body: some View {
        if let layout = monitor.session.layout, let layer = layout[position] {
            let stale = preferences.needsReview(for: layout)
            let links = LayerAppLinks(layout, profile: position.profile, preferences: preferences)
            let conflict = links.conflicts.contains(position)
            VStack(alignment: .leading, spacing: 9) {
                Text("Linked app").font(.headline).accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    appPicker(layout, layer: layer, conflict: conflict)
                    Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Refresh running apps")
                        .accessibilityLabel("Refresh running apps")
                }
                .disabled(!editable || stale || position.bindingRestriction != nil)
                if stale {
                    Label(preferences.staleLayerSettingsMessage, systemImage: "exclamationmark.triangle")
                } else if conflict {
                    Label("Duplicate links are skipped. Choose another app or unlink a layer.", systemImage: "exclamationmark.triangle")
                } else {
                    Text("Use Input’s link, unlink this layer or choose a running app.")
                        .foregroundStyle(.secondary)
                }
                if !stale && !preferences.hasSameLinks(as: monitor.preferences) && preferences.hasActiveLayerSettings {
                    Text(reviewsOnSave ? "Review this link and your existing keys together after saving." :
                        "After saving, review the layer order in Device → App switching.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .task(id: refresh) {
                let groups = try? await monitor.bindings.discover(only: [FocusAppActions.actionID])
                guard !Task.isCancelled else { return }
                apps = RunningAppOption.available(in: groups?.first?.options ?? [])
            }
        }
    }

    private func appPicker(_ layout: InputLayout, layer: PadLayer, conflict: Bool) -> some View {
        let fallback = layout.linkedApplicationName(at: position) ?? "No link"
        var choices: [AppPicker<AppLinkChoice>.Choice] = [
            .init("Input · \(fallback)", .input), .init("No app", .unlinked)
        ]
        choices += apps.map { .init($0.label, .app($0.id)) }
        let selected = preferences.appChoice(at: position)
        if case .app(let saved) = selected, !choices.contains(where: { $0.value == selected }) {
            let name = FocusAppActions.displayName(for: saved) ?? "Saved app"
            choices.append(.init("\(name) · Unavailable", selected))
        }
        let status = conflict ? ", duplicate link" : ""
        let label = "Linked app for layer \(position.layer), \(layer.name)\(status)"
        let selection = Binding(get: { selected }, set: { preferences.setApp($0, at: position, in: layout) })
        return AppPicker(label: label, choices: choices, selection: selection)
            .accessibilityRepresentation {
                Picker(label, selection: selection) {
                    ForEach(choices, id: \.value) { item in Text(item.title).tag(item.value) }
                }
            }
    }
}
