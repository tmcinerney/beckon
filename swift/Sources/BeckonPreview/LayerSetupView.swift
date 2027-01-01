import BeckonActions
import CreatorMicroMonitor
import SwiftUI

struct LayerSetupButton: View {
    let layout: InputLayout
    let position: LayerPosition
    @Binding var preferences: PadPreferences
    let groups: [ActionGroup]
    let bindings: BindingPicker
    let refresh: () -> Void
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { Label("Quick setup…", systemImage: "wand.and.stars") }
            .help("Suggest compatible actions for empty keys on this layer.")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                LayerSetupView(layout: layout, position: position, preferences: $preferences,
                               groups: groups, bindings: bindings, refresh: {
                    showing = false
                    refresh()
                }, close: { showing = false })
            }
            .onChange(of: position) { _ in showing = false }
    }
}

struct LayerSetupView: View {
    let layout: InputLayout
    @Binding var preferences: PadPreferences
    let groups: [ActionGroup]
    let bindings: BindingPicker
    let refresh: () -> Void
    let close: () -> Void
    @State private var plan: LayerSetup
    @State private var selected: Set<PhysicalKey>
    @State private var lightKeys = false

    init(layout: InputLayout, position: LayerPosition, preferences: Binding<PadPreferences>,
         groups: [ActionGroup], bindings: BindingPicker, refresh: @escaping () -> Void, close: @escaping () -> Void) {
        self.layout = layout
        self._preferences = preferences
        self.groups = groups
        self.bindings = bindings
        self.refresh = refresh
        self.close = close
        let plan = LayerSetup(layout: layout, position: position, preferences: preferences.wrappedValue, groups: groups)
        _plan = State(initialValue: plan)
        // A previously unbound agent is never pinned without a selection.
        let mic = plan.suggestions.filter { $0.choice.id.action == plan.dictation?.id }
        _selected = State(initialValue: Set(mic.map(\.id)))
    }

    var access = ShortcutAccess.Services.system

    private var proposed: PadPreferences? {
        plan.applying(selected, lightKeys: lightKeys, in: layout, to: preferences)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let layer = layout[plan.position]?.name ?? "Unknown"
            Text("Quick setup · \(plan.position.layer) · \(layer)").font(.title3.weight(.semibold))
            Text(plan.skipped == 0 ? "Choose assignments to add to this layer." :
                 "Your \(plan.skipped) existing \(plan.skipped == 1 ? "assignment stays" : "assignments stay") in place.")
                .font(.callout).foregroundStyle(.secondary)
            if plan.agentSources.count > 1 {
                HStack {
                    Text("Agent source").accessibilityHidden(true)
                    AppPicker(label: "Agent source",
                              choices: [.init("Choose a source…", nil)] + plan.agentSources.map { .init($0.name, $0.id) },
                              selection: Binding(get: { plan.selectedSource }, set: selectSource))
                        .help("Choose a source for suggestions on this layer. Edit individual keys in the Key inspector.")
                }
            }
            if !plan.suggestions.isEmpty {
                ForEach(plan.suggestions) { item in
                    Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { on in
                        if on { selected.insert(item.id) } else { selected.remove(item.id) }
                    })) {
                        HStack(spacing: 10) {
                            Text(item.label).font(.callout.monospacedDigit()).frame(width: 90, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.choice.displayTitle ?? bindings.title(for: item.choice.id)).fontWeight(.medium)
                                Text(item.choice.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(item.choice.gestureLabel).font(.caption)
                        }.lineLimit(1).truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityLabel("\(item.label) · \(item.choice.displayTitle ?? bindings.title(for: item.choice.id))")
                    .help(item.choice.help)
                }
            } else if plan.agentUnavailable == nil, plan.agentSources.count <= 1 || plan.selectedSource != nil {
                Text("No new bindings to suggest. You can still assign individual keys.")
                    .foregroundStyle(.secondary)
            }
            if let reason = plan.agentUnavailable, !reason.isEmpty {
                Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let reason = plan.micUnavailable {
                Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let setup = plan.micSetup, plan.dictation != nil || !access.canPost() {
                    ShortcutAccess(setup: setup, services: access, refresh: refresh)
                }
            }
            if let mic = plan.suggestions.first(where: { $0.choice.id.action == plan.dictation?.id }),
               selected.contains(mic.id), let mode = mic.choice.instructions {
                Text(mode.guidance)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if preferences.bluetoothKeyLighting == .off || preferences.usbKeyLighting == .off {
                Divider()
                Toggle("Light up assigned keys on press", isOn: $lightKeys)
                    .toggleStyle(.checkbox).disabled(preferences.needsReview(for: layout))
                Text("All layers · Bluetooth up to 25% · USB up to 100%. Confirm the layer order at review to enable pad lights. A merged mic uses both LEDs.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Text("Review before enabling.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Add to draft") {
                    guard let proposed else { return }
                    preferences = proposed
                    close()
                }.disabled(proposed == nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(idealWidth: 444, maxWidth: 444).fixedSize(horizontal: false, vertical: true)
    }

    private func selectSource(_ source: ActionID?) {
        let next = LayerSetup(layout: layout, position: plan.position, preferences: plan.original, groups: groups,
                              source: .selected(source))
        let retained = next.suggestions.filter { row in
            plan.suggestions.contains { $0.id == row.id && $0.choice.id == row.choice.id }
        }
        selected.formIntersection(retained.map(\.id))
        plan = next
    }
}
