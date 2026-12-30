import SwiftUI
import CreatorMicroMonitor

struct RevertSettingsChanges: View {
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button("Revert Changes", action: action)
            .buttonStyle(.link).controlSize(.small).disabled(!enabled)
    }
}

struct KeyLayoutSettings: View {
    struct Preview {
        var selected: Int
        var position: LayerPosition
        var neighbour: Int?
        var auxiliary: Control?

        var selection: Control {
            get { auxiliary ?? .key(selected) }
            set {
                switch newValue {
                case .dial, .stick: auxiliary = newValue
                case .key(let number):
                    auxiliary = nil
                    selected = number
                    neighbour = nil
                case .sensor: break
                }
            }
        }
    }

    let session: MonitorSession
    @Binding var preferences: PadPreferences
    @Binding var preview: Preview
    @State private var selectedSector = 0
    let draftIsCurrent: Bool
    let settingsManaged: Bool
    let revert: RevertSettingsChanges

    private var layout: InputLayout? { session.layout }
    private var layer: PadLayer? { layout?[preview.position] }
    private var cap: KeyPair? { preferences.cap(at: preview.selected) }
    private var choices: [KeyPair] {
        let caps = preferences.caps
        return KeyPair.neighbours(of: preview.selected).filter { pair in
            !caps.contains { $0.contains(pair.first) || $0.contains(pair.second) }
        }.sorted { left, right in
            // Prefer the fitted mic pair and then a horizontal neighbor.
            func rank(_ pair: KeyPair) -> Int { pair.numbers == [11, 12] ? 0 : pair.vertical ? 2 : 1 }
            return rank(left) < rank(right)
        }
    }
    private var pair: KeyPair? {
        cap ?? choices.first(where: { $0.contains(preview.neighbour ?? 0) }) ?? choices.first
    }

    var body: some View {
        let controls = ControlLayoutPresentation(layer: layer, caps: preferences.caps)
        return HStack(spacing: 22) {
            VStack(spacing: 16) {
                KeypadView(session: session, position: preview.position, selection: $preview.selection,
                           controls: controls, layoutOnly: true)
                    .frame(maxWidth: 302, maxHeight: 302)
                Text("Select a key, encoder or joystick.").font(.callout).foregroundStyle(.secondary)
            }.frame(minWidth: 240, idealWidth: 309, maxWidth: 309)
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    if let control = preview.auxiliary {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(controls[control].inspectionTitle).font(.title3.bold())
                            layerMenu
                            controls[control].owner?.caption
                            ControlAssignments(control: control, layer: layer, selectedSector: $selectedSector)
                                .onChange(of: preview.position) { _ in selectedSector = 0 }
                                .onDisappear { selectedSector = 0 }
                        }
                        .disabled(!draftIsCurrent)
                    } else {
                        capEditor(controls[preview.selection]).padding(.top, 2)
                    }
                }
                Divider()
                revert
            }
            .padding(17).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func capEditor(_ presentation: ControlPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(cap?.label ?? "Key \(preview.selected)").font(.title3.bold())
                Spacer()
                Text("All layers").foregroundStyle(.secondary).font(.callout)
            }
            Picker("Key layout", selection: Binding(
                get: { cap != nil },
                set: { enabled in
                    guard let pair else { return }
                    preferences.setWide(pair, enabled: enabled)
                    preview.neighbour = pair.first == preview.selected ? pair.second : pair.first
                })) {
                    Text("Merged").tag(true)
                    Text("Separate").tag(false)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(pair == nil || settingsManaged)
            if let cap {
                Label(cap.vertical ? "One tall key" : "One wide key", systemImage: "link")
                    .foregroundStyle(.secondary).frame(height: 23)
            } else if let pair {
                Picker("Merge with", selection: Binding(
                    get: { pair },
                    set: { preview.neighbour = $0.first == preview.selected ? $0.second : $0.first })) {
                    ForEach(choices, id: \.self) { item in
                        Text("Key \(item.first == preview.selected ? item.second : item.first) · \(item.vertical ? "Vertical" : "Horizontal")")
                            .tag(item)
                    }
                }.frame(height: 23).disabled(settingsManaged)
            } else {
                Text("Split a neighboring key to merge here.").foregroundStyle(.secondary)
            }
            Divider()
            layerMenu
            presentation.owner?.caption
            assignments(presentation)
        }
        .disabled(!draftIsCurrent)
    }

    private var layerMenu: some View {
        let title = layer.map { "\(preview.position.layer) · \($0.name)" } ?? "No saved layout"
        return HStack {
            Text("Preview layer").foregroundStyle(.secondary)
            Spacer()
            SavedLayerMenu(layout: layout, position: preview.position, title: title, select: { preview.position = $0 })
                .frame(maxWidth: 172).disabled(layout == nil)
                .accessibilityLabel("Preview layer")
                .accessibilityValue(title)
                .help("Choose a layer to preview its assignments.")
        }
    }

    @ViewBuilder private func assignments(_ presentation: ControlPresentation) -> some View {
        if layer != nil {
            if presentation.pair != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.name).fontWeight(.medium)
                    Text(presentation.detail).font(.callout).foregroundStyle(.secondary)
                }
                .help(presentation.help)
            }
            ForEach(presentation.members) { member in
                HStack(spacing: 8) {
                    Text("\(member.id)").font(.callout.weight(.semibold).monospacedDigit())
                        .frame(width: 28, height: 26)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(member.name).lineLimit(1)
                        if let hint = member.hint {
                            Text(hint.source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(member.code).foregroundStyle(.secondary).font(.caption.monospaced()).lineLimit(1)
                }
                .help(member.name + " · " + member.detail)
                .accessibilityElement(children: .combine)
            }
            if let reason = presentation.eligibility?.reason {
                Label(reason, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if presentation.canObserve {
                Text(presentation.pair == nil ? "Each key has its own press count."
                     : "Either side starts one press. Both must release.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("Connect the pad to review how these switches are assigned on each layer.")
                .foregroundStyle(.secondary)
        }
    }
}
