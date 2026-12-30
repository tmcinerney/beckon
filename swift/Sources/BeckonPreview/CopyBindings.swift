import BeckonActions
import CreatorMicroMonitor
import SwiftUI

struct CopyBindingsMenu: View {
    let layout: InputLayout
    let destination: LayerPosition
    @Binding var preferences: PadPreferences
    let groups: [ActionGroup]
    var title: ((ActionReference) -> String)? = nil
    @State private var presented = false

    var body: some View {
        let sources = CopyBindingsReview.sources(in: layout, destination: destination, preferences: preferences)
        Button {
            presented = true
        } label: {
            Label("Copy from layer…", systemImage: "square.on.square")
        }
        .disabled(sources.isEmpty)
        .help(sources.isEmpty ? "Assign an action on another layer first." : "Review bindings from another saved layer.")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            CopyBindingsReview(layout: layout, destination: destination, preferences: $preferences,
                               groups: groups, source: sources.first, title: title) { presented = false }
        }
        .onChange(of: destination) { _ in presented = false }
    }
}

struct CopyBindingsReview: View {
    let layout: InputLayout
    let destination: LayerPosition
    @Binding var preferences: PadPreferences
    let groups: [ActionGroup]
    var title: ((ActionReference) -> String)?
    let close: () -> Void

    @State private var source: LayerPosition?
    @State private var selection = Set<PhysicalKey>()
    @State private var approvedReplacement: ReplacementReview?
    @State private var error: String?

    private struct ReplacementReview: Equatable {
        let preferences: PadPreferences
        let layoutRevision: String
        let destination: LayerPosition
        let selection: Set<PhysicalKey>
    }

    init(layout: InputLayout, destination: LayerPosition, preferences: Binding<PadPreferences>,
         groups: [ActionGroup], source: LayerPosition?, title: ((ActionReference) -> String)? = nil,
         close: @escaping () -> Void) {
        self.layout = layout
        self.destination = destination
        self._preferences = preferences
        self.groups = groups
        self.title = title
        self.close = close
        self._source = State(initialValue: source)
    }

    var body: some View {
        let plan = source.map { LayerBindingCopy(source: $0, destination: destination, layout: layout,
                                                preferences: preferences, groups: groups) }
        let rows = plan?.rows ?? []
        let selected = rows.filter { selection.contains($0.id) && $0.canCopy }
        let needsReplacement = selected.contains {
            if case .replace = $0.disposition { return true }
            return false
        }
        let replacement = ReplacementReview(preferences: preferences, layoutRevision: layout.revision,
                                            destination: destination, selection: selection)
        let replaceExisting = approvedReplacement == replacement
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Copy bindings").font(.headline)
                Text("To \(layerName(destination))").foregroundStyle(.secondary)
            }
            Picker("Source layer", selection: $source) {
                ForEach(Self.sources(in: layout, destination: destination, preferences: preferences), id: \.self) { position in
                    Text(layerName(position)).tag(Optional(position))
                }
            }
            .accessibilityLabel("Source layer")
            if rows.isEmpty {
                Text("No bindings to copy from this layer.").foregroundStyle(.secondary)
            } else {
                let choices = VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        bindingRow(row)
                        Divider()
                    }
                }.padding(.horizontal, 8)
                ScrollView { choices }
                    .accessibilityRepresentation { choices }
                    .frame(height: 164)
                    .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
            }
            if needsReplacement {
                Toggle("Replace selected existing bindings", isOn: Binding(
                    get: { approvedReplacement == replacement },
                    set: { approvedReplacement = $0 ? replacement : nil }
                )).toggleStyle(.checkbox)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
            }
            Text("Save in Layer tools to keep the copied bindings.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Copy to Draft") {
                    guard let draft = plan?.applying(selection, replaceExisting: replaceExisting, layout: layout,
                                                     to: preferences) else {
                        error = "The layer or bindings changed. Review the current assignments and try again."
                        return
                    }
                    preferences = draft
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty || (needsReplacement && !replaceExisting))
            }
        }
        .padding(18)
        .frame(width: 430)
        .onChange(of: source) { _ in reset() }
        .onChange(of: preferences) { _ in reset() }
    }

    private func bindingRow(_ row: LayerBindingCopy.Row) -> some View {
        let pin = row.pin
        let description = "\(pin.keyLabel) · \(gestureLabel(pin))"
        let name = actionName(pin.target)
        let detail = switch row.disposition {
        case .add: ""
        case .replace(let existing): "Replaces \(actionName(existing.target)) · \(gestureLabel(existing))"
        case .skip(let reason): reason
        }
        return Toggle(isOn: Binding(get: { selection.contains(row.id) }, set: { selected in
            if selected { selection.insert(row.id) } else { selection.remove(row.id) }
            approvedReplacement = nil
            error = nil
        })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(description).font(.callout.weight(.medium))
                Text(name).lineLimit(2)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!row.canCopy)
        .accessibilityLabel(["Copy \(description)", name, detail].filter { !$0.isEmpty }.joined(separator: ", "))
        .padding(.vertical, 8)
    }

    private func gestureLabel(_ pin: KeyBinding) -> String {
        pin.gestureLabel(using: groups.first { $0.id == pin.target.action }?.descriptor)
    }

    private func actionName(_ reference: ActionReference) -> String {
        if let title { return title(reference) }
        guard let group = groups.first(where: { $0.id == reference.action }) else { return reference.action.rawValue }
        let detail = group.options.first(where: { $0.id == reference })?.detail ?? ""
        return detail.isEmpty ? group.name : "\(group.name) · \(detail)"
    }

    private func layerName(_ position: LayerPosition) -> String {
        guard let layer = layout[position] else { return "Layer \(position.layer)" }
        let name = layer.name.isEmpty ? "Layer \(position.layer)" : "\(position.layer) · \(layer.name)"
        return "\(layer.profile) · \(name)"
    }

    private func reset() {
        selection.removeAll()
        approvedReplacement = nil
        error = nil
    }

    static func sources(in layout: InputLayout, destination: LayerPosition, preferences: PadPreferences) -> [LayerPosition] {
        guard KeypadGeometry.liveLayers.contains(destination.layer), layout[destination] != nil else { return [] }
        return Set(preferences.bindings.map(\.id.position)).filter {
            $0 != destination && layout[$0] != nil && KeypadGeometry.liveLayers.contains($0.layer)
        }.sorted { ($0.profile, $0.layer) < ($1.profile, $1.layer) }
    }
}
