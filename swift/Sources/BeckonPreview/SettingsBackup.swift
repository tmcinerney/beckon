import AppKit
import CreatorMicroMonitor
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct SettingsBackupMenu: View {
    let current: PadPreferences
    @Binding var draft: PadPreferences
    let layout: InputLayout?
    let canEdit: Bool
    let settingsURL: URL
    var didRestore: () -> Void = {}

    @State private var working = false
    @State private var review: Review?
    @State private var problem: String?

    private struct Review: Identifiable {
        let id = UUID()
        let name: String
        let restore: SettingsBackup.Restore
    }

    var body: some View {
        Menu {
            Button("Export Saved Preferences…", action: export)
            Button("Restore to Draft…", action: open).disabled(!canEdit)
        } label: {
            Label("Backup", systemImage: "externaldrive")
        }
        .disabled(working)
        .help("Back up saved Beckon preferences or review a backup before replacing this draft.")
        .sheet(item: $review) { item in
            BackupReview(name: item.name, restore: item.restore, draft: $draft, layout: layout,
                         canEdit: canEdit, didRestore: didRestore, close: { review = nil })
        }
        .alert("Preferences backup", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "Export Beckon preferences"
        panel.prompt = "Export"
        panel.message = "Choose a new file. The backup contains private local binding destinations and app paths."
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Beckon Settings Backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let preferences = current
        let activeURL = settingsURL
        working = true
        Task {
            defer { working = false }
            do {
                try await Task.detached { try SettingsBackup.export(preferences, to: url, protecting: activeURL) }.value
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func open() {
        guard canEdit else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Beckon preferences backup"
        panel.prompt = "Review"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let baseline = draft
        let input = layout
        working = true
        Task {
            defer { working = false }
            do {
                let restore = try await Task.detached {
                    try SettingsBackup.prepareRestore(from: url, replacing: baseline, layout: input)
                }.value
                review = Review(name: url.lastPathComponent, restore: restore)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

struct BackupReview: View {
    let name: String
    let restore: SettingsBackup.Restore
    @Binding var draft: PadPreferences
    let layout: InputLayout?
    let canEdit: Bool
    let didRestore: () -> Void
    let close: () -> Void

    var body: some View {
        let changes = restore.changes
        let replacement = try? restore.replacement(for: draft, layout: layout)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Replace the settings draft?").font(.headline)
            Text(name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(name)
            let profiles = changes.profileCount == 1 ? "1 profile" : "\(changes.profileCount) profiles"
            let layers = changes.layerCount == 1 ? "1 layer" : "\(changes.layerCount) layers"
            if changes.layerCount > 0 {
                Text("\(profiles) · \(layers)").fontWeight(.medium)
                HStack(spacing: 12) {
                    Label("\(changes.addedPins) added", systemImage: "plus.circle")
                    Label("\(changes.changedPins) changed", systemImage: "pencil.circle")
                    Label("\(changes.removedPins) removed", systemImage: "minus.circle")
                }.font(.callout)
            } else {
                Text("Bindings are unchanged.")
            }
            if changes.changesWideCaps {
                Text("Wide key layout will change.").help("Wide keys before and after · \(changes.previousCaps) → \(changes.restoredCaps)")
            }
            if changes.changesAppLinking { Text("App linking options will change.") }
            if changes.changesLighting { Text("Lighting options will change.") }
            Text("This only replaces the draft. Review the restored targets, then save in Settings. Bindings stay paused until you enable them.")
                .foregroundStyle(.secondary)
            if !canEdit || replacement == nil { Text("The draft or Input layout changed. Open the backup again.") }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Replace Draft") {
                    guard canEdit, let value = try? restore.replacement(for: draft, layout: layout) else { return }
                    draft = value
                    didRestore()
                    close()
                }
                .disabled(!canEdit || replacement == nil)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}
