import AppActivation
import SwiftUI

struct PresetReview: View {
    let preset: ShortcutPreset
    let cancel: () -> Void
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add shortcut preset?").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text(preset.name).font(.headline)
                Text(preset.bundleID).font(.callout.monospaced()).textSelection(.enabled)
                Text(preset.id.rawValue).font(.caption).foregroundStyle(.secondary)
            }
            let rows = VStack(spacing: 10) {
                ForEach(preset.actions, id: \.shortcut) { item in
                    HStack {
                        Text(item.title)
                        Spacer(minLength: 12)
                        Text(item.shortcut).font(.body.monospaced().weight(.medium))
                    }
                }
            }.padding(12)
            ScrollView { rows }
            .accessibilityRepresentation { rows }
            .frame(height: min(184, 25 + CGFloat(preset.actions.count) * 30))
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            Text("Beckon keeps a copy on this Mac. Assign shortcuts in the Key inspector and review them before use. They only run while the selected app is in front.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Add to Draft", action: add).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 410).fixedSize(horizontal: false, vertical: true)
    }
}
