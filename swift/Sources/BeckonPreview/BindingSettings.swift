import SwiftUI
import CreatorMicroMonitor
import BeckonActions
import AppActivation

extension LayerPosition {
    var bindingRestriction: String? {
        let supported = KeypadGeometry.liveLayers
        guard !supported.contains(layer) else { return nil }
        return "Bindings work on layers \(supported.lowerBound)–\(supported.upperBound)."
    }
}

/// Both inspectors refresh on demand. An older task must never replace
/// a newer discovery result or a draft edited while it was running.
@MainActor
private struct PickerChoices: DynamicProperty {
    @State private(set) var revision = 0
    @State private(set) var groups: [ActionGroup]?
    @State private(set) var problem: String?

    func refresh() { revision += 1 }

    func load(_ bindings: BindingPicker, pins: [KeyBinding]) async {
        groups = nil
        problem = nil
        do {
            let fresh = try await bindings.discover(resolving: pins)
            if !Task.isCancelled { groups = fresh }
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    func title(_ reference: ActionReference, in bindings: BindingPicker) -> String {
        groups?.first { $0.id == reference.action }?.options.first { $0.id == reference }?.displayTitle
            ?? bindings.title(for: reference)
    }
}

/// Picking a key or an action edits only this draft. Discovery never runs an action.
struct BindingSettings: View {
    let layout: InputLayout?
    let bindings: BindingPicker
    @Binding var preferences: PadPreferences
    let position: LayerPosition
    let number: Int
    let editable: Bool
    private var choices = PickerChoices()

    private var layer: PadLayer? { layout?[position] }
    private var bindingRestriction: String? { position.bindingRestriction }
    private var canEditBinding: Bool { editable && bindingRestriction == nil }
    private var key: PhysicalKey {
        PhysicalKey(position: position, number: preferences.members(of: number).first ?? number)
    }
    private var pin: KeyBinding? { preferences.binding(for: key) }
    private var title: String { layer.map { "\(position.layer) · \($0.name)" } ?? "No saved layer" }

    private func eligibility(_ number: Int) -> RehearsalEligibility {
        layer?.rehearsalEligibility(for: number, cap: preferences.cap(at: number)) ?? .invalidKey
    }

    private enum Field: String { case action = "Action", lighting = "Key light" }
    @State private var field: Field = .action

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(KeyBinding.keyLabel(for: preferences.members(of: key.number))).font(.title2.weight(.semibold))
                    Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if bindingRestriction == nil {
                    if let layout, let groups = choices.groups {
                        shortcutButton(layout, groups: groups)
                            .controlSize(.small).labelStyle(.titleOnly)
                            .disabled(!canEditBinding || preferences.conflictingBinding != nil)
                    }
                    Button { choices.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh available actions").accessibilityLabel("Refresh available actions")
                }
            }
            editFields
        }
        .onChange(of: key) { _ in field = .action }
        .onChange(of: pin?.target) { _ in field = .action }
        .task(id: choices.revision) { await choices.load(bindings, pins: preferences.bindings) }
    }

    private var editFields: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                if let pin, bindingRestriction == nil {
                    Text(choices.title(pin.target, in: bindings)).lineLimit(1).truncationMode(.middle)
                        .help(choices.title(pin.target, in: bindings))
                    Spacer(minLength: 3)
                    Button("Remove") { preferences.remove(pin) }
                        .accessibilityLabel("Remove binding for \(pin.keyLabel)")
                        .controlSize(.small).disabled(!editable)
                } else if bindingRestriction != nil || eligibility(key.number) != .eligible {
                    let saved = ControlPresentation(.key(key.number), layer: layer, pair: preferences.cap(at: key.number))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(saved.name).lineLimit(1)
                        saved.owner?.caption
                    }
                } else {
                    Text("Unassigned").foregroundStyle(.secondary)
                }
            }
            if let layout, let pin, !pin.matches(layout) {
                Text("Input’s layout changed. Choose the action again to review this key.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let pin, bindings.descriptor(for: pin.target) == nil {
                Text("This action needs an integration. Check Device → Integrations.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let pin, let layout, bindingRestriction == nil, pin.matches(layout) {
                Picker("Edit binding", selection: $field) {
                    Text(Field.action.rawValue).tag(Field.action)
                    Text(Field.lighting.rawValue).tag(Field.lighting)
                }
                .labelsHidden().pickerStyle(.segmented)
                if field == .lighting {
                    ScrollView {
                        BindingLightEditor(pin: pin, layout: layout, preferences: $preferences,
                                           agents: bindings.descriptor(for: pin.target)?.role == .agent)
                            .id(pin.target).disabled(!canEditBinding || preferences.conflictingBinding != nil)
                            .padding(.vertical, 6)
                    }
                } else {
                    if pin.trigger == .tap, bindings.trigger(for: pin.target) == .tap {
                        GesturePicker(pin: pin, layout: layout, preferences: $preferences)
                            .disabled(!canEditBinding || preferences.conflictingBinding != nil)
                    } else if let guidance = bindings.descriptor(for: pin.target)?.instructions(pin.target)?.guidance {
                        Text(guidance).font(.callout).foregroundStyle(.secondary).lineLimit(3).help(guidance)
                    }
                    targets
                }
            } else {
                targets
            }
        }
    }

    @ViewBuilder private func shortcutButton(_ layout: InputLayout, groups: [ActionGroup]) -> some View {
        let destination = key
        if groups.contains(where: { $0.id == ShortcutActions.actionID }) {
            ShortcutEditorButton(apps: groups.first { $0.id == FocusAppActions.actionID }?.options ?? []) { choice in
                guard key == destination, canEditBinding, self.layout?.revision == layout.revision,
                      preferences.bind(choice, to: destination, in: layout) else { return }
                choices.refresh()
            }
            .id(destination)
            .disabled(eligibility(destination.number) != .eligible)
        }
    }

    @ViewBuilder private var targets: some View {
        if let bindingRestriction {
            message(bindingRestriction)
        } else if let reason = eligibility(key.number).reason {
            message(reason)
        } else if let problem = choices.problem {
            message(problem)
        } else if let groups = choices.groups {
            if let layout {
                ActionChoices(groups: ordered(groups), key: key, preferences: $preferences, layout: layout,
                              editable: canEditBinding && preferences.conflictingBinding == nil,
                              title: { choices.title($0, in: bindings) }, refresh: choices.refresh)
                    .id(key)
            }
        } else {
            ProgressView("Finding available actions…").controlSize(.small)
        }
    }

    private func ordered(_ groups: [ActionGroup]) -> [ActionGroup] {
        var visible = groups.filter { $0.descriptor.showWhenEmpty || $0.descriptor.manualEntry != nil || !$0.options.isEmpty }
        let face = ControlPresentation(.key(key.number), layer: layer, pair: preferences.cap(at: key.number))
        let dictation = visible.first { $0.descriptor.role == .dictation }
        let first = pin?.target.action ?? (face.isDictationFace ? dictation?.id : nil)
        if let index = visible.firstIndex(where: { $0.id == first }), index > 0 {
            let selected = visible.remove(at: index)
            visible.insert(selected, at: 0)
        }
        return visible
    }

    private func message(_ description: String) -> some View {
        Label(description, systemImage: "info.circle").foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(16)
    }
}

struct LayerBindingTools: View {
    let layout: InputLayout
    let position: LayerPosition
    @Binding var preferences: PadPreferences
    let bindings: BindingPicker
    let editable: Bool

    private var choices = PickerChoices()
    @State private var requesting = false

    private var canEdit: Bool {
        editable && position.bindingRestriction == nil && preferences.conflictingBinding == nil
    }

    var body: some View {
        Group {
            if requesting {
                ProposalEditor(position: position, layout: layout, preferences: $preferences, bindings: bindings) {
                    requesting = false
                    choices.refresh()
                }
                .disabled(!canEdit)
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    Text("Layer tools").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Use the Key inspector for individual actions and lights.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let groups = choices.groups {
                        LayerSetupButton(layout: layout, position: position, preferences: $preferences,
                                         groups: groups, bindings: bindings, refresh: choices.refresh)
                            .disabled(!canEdit)
                        CopyBindingsMenu(layout: layout, destination: position, preferences: $preferences,
                                         groups: groups, title: { choices.title($0, in: bindings) })
                            .disabled(!canEdit)
                    } else if let problem = choices.problem {
                        Text(problem).font(.callout).foregroundStyle(.secondary)
                        Button("Retry action discovery") { choices.refresh() }
                    } else {
                        ProgressView("Finding available actions…").controlSize(.small)
                    }
                    Button { requesting = true } label: {
                        Label("Paste binding request…", systemImage: "clipboard")
                    }
                    .disabled(!canEdit)
                    .help("Review a binding proposed in a chat for an empty key on this layer.")
                }
            }
        }
        .task(id: choices.revision) { await choices.load(bindings, pins: preferences.bindings) }
    }
}
