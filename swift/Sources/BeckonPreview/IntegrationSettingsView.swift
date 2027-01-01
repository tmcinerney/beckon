import AppActivation
import BeckonActions
import CreatorMicroMonitor
import SwiftUI
import UniformTypeIdentifiers

/// Optional providers expose app-specific work. Built-in shortcuts and lights
/// are available on their own, even with an empty registry.
struct IntegrationSettingsView: View {
    let registry: IntegrationRegistry
    @Binding var selection: IntegrationSettings
    let bindings: [KeyBinding]
    let revert: RevertSettingsChanges
    var refresh: @MainActor () async -> Void = {}
    @State private var lookup = 0
    @State private var loading = false
    @State private var importing = false
    @State private var candidate: ShortcutPreset?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let content = VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "keyboard").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Built into Beckon").font(.headline)
                        Text("Use the Key inspector to assign app focus, shortcuts and key lights.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Divider()
                HStack {
                    section("Optional integrations")
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                    Button { lookup += 1 } label: {
                        Label("Refresh integrations", systemImage: "arrow.clockwise")
                    }.controlSize(.small).disabled(loading)
                }
                let bundled = registry.integrations.filter { entry in !selection.presets.contains { $0.id == entry.id } }
                if bundled.isEmpty {
                    Text("This build has no optional integrations.").foregroundStyle(.secondary)
                }
                ForEach(bundled) { item in
                    row(item)
                }
                HStack {
                    section("Shortcut presets")
                    Spacer()
                    Button("Add Preset…") { importing = true }.controlSize(.small)
                }
                if selection.presets.isEmpty {
                    Text("Import a JSON file of named shortcuts for one app. You choose which keys to assign.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(selection.presets) { preset in
                    row(preset.integration, preset: preset)
                }
                if !registry.conflicts.isEmpty {
                    Label("Conflicting actions are unavailable. Check the installed presets.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            ScrollView { content }.accessibilityRepresentation { content }
            HStack {
                revert
                Spacer()
                Text("Turning an integration off keeps its key assignments.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .task(id: lookup) {
            loading = true
            await refresh()
            loading = false
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task {
                do {
                    let url = try result.get()
                    candidate = try await ShortcutPreset.loadFile(url)
                } catch { problem = error.localizedDescription }
            }
        }
        .sheet(item: $candidate) { value in
            PresetReview(preset: value, cancel: { candidate = nil }, add: {
                do {
                    try selection.add(value)
                    candidate = nil
                } catch {
                    candidate = nil
                    problem = error.localizedDescription
                }
            })
        }
        .alert("Couldn’t add the preset", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }

    private func row(_ entry: Integration, preset: ShortcutPreset? = nil) -> some View {
        let count = bindings.filter { entry.actions.contains($0.target.action) }.count
        let included = Binding(get: { selection.includes(entry) }, set: { selection.set(entry, enabled: $0) })
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(entry.name).fontWeight(.semibold)
                    if count > 0 {
                        Text("\(count) \(count == 1 ? "binding" : "bindings")").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(entry.summary).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if let preset {
                Button {
                    selection.remove(preset)
                } label: {
                    Image(systemName: "minus.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Remove \(preset.name)")
                    .help("Remove the preset on Save. Existing key assignments are kept.")
            }
            Toggle(entry.name, isOn: included)
                .toggleStyle(.switch).labelsHidden().controlSize(.small).accessibilityLabel("Enable \(entry.name)")
                .disabled(registry.conflicts.contains(entry.id))
        }
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }
}
