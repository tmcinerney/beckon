import SwiftUI
import CreatorMicroMonitor

struct LayerNavigation {
    let layout: InputLayout?
    let position: LayerPosition
    let active: LayerPosition?
    let browsing: Bool

    func canSelect(_ target: LayerPosition) -> Bool {
        guard layout?[target] != nil, target != position else { return false }
        return browsing || (target.profile == active?.profile && KeypadGeometry.liveLayers.contains(target.layer))
    }

    func adjacent(_ offset: Int) -> LayerPosition? {
        let target = LayerPosition(profile: position.profile, layer: position.layer + offset)
        return canSelect(target) ? target : nil
    }

    /// Cycle from a confirmed device position. Never infer it from a preview.
    var cycleTarget: LayerPosition? {
        guard !browsing, active == position, let layout, layout[position] != nil,
              KeypadGeometry.liveLayers.contains(position.layer),
              KeypadGeometry.liveLayers.contains(layout.profiles[position.profile].count) else { return nil }
        if let next = adjacent(1) { return next }
        let first = LayerPosition(profile: position.profile, layer: 1)
        return canSelect(first) ? first : nil
    }

    func previewProfile(_ profile: Int) -> LayerPosition? {
        let target = LayerPosition(profile: profile, layer: 1)
        return layout?[target] == nil || profile == position.profile ? nil : target
    }
}

struct LayerBar: View {
    let navigation: LayerNavigation
    let checking: Bool
    let canChangeMode: Bool
    let canSelectLayer: Bool
    let testing: Bool
    let chooseLayer: (LayerPosition) -> Void
    let stepLayer: (LayerPosition) -> Void
    let chooseProfile: (LayerPosition) -> Void
    private var layout: InputLayout? { navigation.layout }
    private var position: LayerPosition { navigation.position }
    private var browsing: Bool { navigation.browsing }
    private var layer: PadLayer? { layout?[position] }
    private var layerSelectionEnabled: Bool { layout != nil && !testing && (browsing || canSelectLayer) }

    var body: some View {
        HStack(spacing: 10) {
            profileSelector
            Divider().frame(height: 19)
            HStack(spacing: 3) {
                step(-1, name: "Previous layer", symbol: "chevron.left")
                ViewThatFits(in: .horizontal) {
                    if let layout, layer != nil, browsing || navigation.active != nil {
                        let layers = layout.profiles[position.profile]
                        HStack(spacing: 4) {
                            ForEach(layers.indices, id: \.self) { index in
                                layerButton(layers[index], number: index + 1)
                            }
                        }
                        .fixedSize()
                    }
                    SavedLayerMenu(layout: layout, position: position, title: title, active: navigation.active,
                                   profile: layer == nil ? navigation.active?.profile : position.profile,
                                   canSelect: navigation.canSelect, select: chooseLayer)
                        .frame(minWidth: 130, maxWidth: 250)
                        .disabled(!layerSelectionEnabled)
                        .accessibilityLabel(browsing ? "Preview saved layer" : "Change layer on pad")
                        .accessibilityValue(title)
                        .help(browsing ? "Preview a saved layer." : "Switch the active layer on the pad.")
                }
                .frame(maxWidth: .infinity)
                step(1, name: "Next layer", symbol: "chevron.right")
            }
        }
        .padding(.horizontal, 20).frame(height: 52)
    }

    private func layerButton(_ layer: PadLayer, number: Int) -> some View {
        let target = LayerPosition(profile: position.profile, layer: number)
        let current = position == target
        let active = navigation.active == target
        let tappable = layerSelectionEnabled && navigation.canSelect(target)
        let label = layer.name.isEmpty ? "Layer \(number)" : "\(number) · \(layer.name)"
        return Button {
            if tappable { chooseLayer(target) }
        } label: {
            HStack(spacing: 6) {
                LayerMarker(layer: layer, active: active)
                Text(layer.name.isEmpty ? "Layer \(number)" : layer.name)
                    .font(.callout.weight(current ? .semibold : .regular))
                    .foregroundStyle(current ? .primary : .secondary)
                if active && !current {
                    Text("On pad").font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.primary.opacity(0.12), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 29)
            .background {
                if current {
                    ActiveLayerGlow(layer: layer)
                } else if active {
                    RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.45))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!tappable && !current)
        .accessibilityLabel(label)
        .accessibilityValue(active ? "Active on pad" : current && browsing ? "Preview only" : "")
        .accessibilityAddTraits(current ? .isSelected : [])
        .help(active ? "\(label) · Active on pad" : browsing ? "Preview \(label)" : "Switch pad to \(label)")
    }

    @ViewBuilder private var profileSelector: some View {
        if let layout, layout.profiles.count > 1 {
            Menu {
                ForEach(layout.profiles.indices, id: \.self) { profile in
                    if let name = layout.profiles[profile].first?.profile {
                        Button {
                            if let target = navigation.previewProfile(profile) { chooseProfile(target) }
                        } label: {
                            if profile == position.profile { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                        .disabled(navigation.previewProfile(profile) == nil)
                    }
                }
            } label: {
                Label(layer?.profile ?? "Profiles", systemImage: "square.3.layers.3d").lineLimit(1)
            }
            .frame(maxWidth: 148, alignment: .leading)
            .disabled(testing || !canChangeMode)
            .accessibilityLabel("Browse saved profile")
            .help("Preview another profile. The pad stays on its current profile.")
        } else {
            let name = layout?.profiles.first?.first?.profile ?? "Profile"
            Label(name, systemImage: "square.3.layers.3d")
                .font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                .frame(maxWidth: 116, alignment: .leading)
                .accessibilityLabel("Profile, \(name)").help("Profile · \(name)")
        }
    }

    private func step(_ offset: Int, name: String, symbol: String) -> some View {
        let target = navigation.adjacent(offset)
        return Button {
            if let target { stepLayer(target) }
        } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold)).frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless).disabled(!layerSelectionEnabled || target == nil)
        .accessibilityLabel(name)
        .help(browsing ? "Preview the \(name.lowercased())." : "Switch to the \(name.lowercased()) on the pad.")
    }

    private var title: String {
        if !browsing && navigation.active == nil { return checking ? "Checking…" : "Unknown" }
        return layer.map { "\(position.layer) · \($0.name)" } ?? "No saved layout"
    }
}

struct SavedLayerMenu: View {
    let layout: InputLayout?
    let position: LayerPosition
    let title: String
    var active: LayerPosition?
    var profile: Int?
    var canSelect: (LayerPosition) -> Bool = { _ in true }
    let select: (LayerPosition) -> Void

    var body: some View {
        Menu {
            if let layout {
                ForEach(layout.profiles.indices, id: \.self) { profileIndex in
                    if (profile == nil || profileIndex == profile), let first = layout.profiles[profileIndex].first {
                        Section(first.profile) {
                            ForEach(layout.profiles[profileIndex].indices, id: \.self) { index in
                                let id = LayerPosition(profile: profileIndex, layer: index + 1)
                                let name = "\(id.layer) · \(layout.profiles[profileIndex][index].name)"
                                Button { select(id) } label: {
                                    if position == id { Label(name, systemImage: "checkmark") } else { Text(name) }
                                }
                                .disabled(!canSelect(id))
                            }
                        }
                    }
                }
            }
        } label: {
            if let layout, let active, let onPad = layout[active], position == active {
                HStack(spacing: 6) { LayerMarker(layer: onPad, active: true); Text(title).lineLimit(1) }
            } else { Text(title).lineLimit(1) }
        }
    }
}

private extension PadLayer {
    var layerTint: AnyShapeStyle {
        guard let pattern = lighting.underglow.pattern ?? lighting.backlight.pattern else {
            return AnyShapeStyle(Color.accentColor)
        }
        if pattern.style == .effect(.rainbow) { return AnyShapeStyle(pattern.ring(at: 0)) }
        return AnyShapeStyle(SavedLightEmission(rgb: pattern.rgb, strength: 1).color)
    }
}

/// The outline marks the reported layer, even while a different layer is
/// being browsed. Static lighting needs no animation timer or extra pad traffic.
private struct ActiveLayerGlow: View {
    let layer: PadLayer
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let border = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let tint = layer.layerTint
        ZStack {
            if !reduceTransparency {
                border.fill(tint).opacity(scheme == .dark ? 0.18 : 0.10)
                ForEach(1...7, id: \.self) { spread in
                    border.inset(by: -CGFloat(spread) + 0.6)
                        .stroke(tint, lineWidth: 1.2)
                        .opacity((scheme == .dark ? 0.55 : 0.38) * exp(-Double(spread) / 2.25))
                }
            }
            border.strokeBorder(.primary.opacity(0.24), lineWidth: 1.6)
            border.strokeBorder(tint, lineWidth: 1.2)
        }.allowsHitTesting(false)
    }
}

struct LayerMarker: View {
    let layer: PadLayer
    var active = false

    var body: some View {
        let tint = layer.layerTint
        Circle()
            .fill(tint)
            .overlay(Circle().stroke(.primary.opacity(0.15), lineWidth: 0.5))
            .background { if active { Circle().fill(tint).blur(radius: 3) } }
            .overlay {
                if active {
                    Circle().inset(by: -2).strokeBorder(.primary.opacity(0.85), lineWidth: 1)
                }
            }
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }
}
