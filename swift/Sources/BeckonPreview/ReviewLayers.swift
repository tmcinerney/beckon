import CreatorMicroMonitor
import SwiftUI

struct ReviewLayers: View {
    let layout: InputLayout?
    let position: LayerPosition?
    let preferences: PadPreferences
    let compact: Bool

    var body: some View {
        if let layout, let position, layout.profiles.indices.contains(position.profile) {
            let layers = layout.profiles[position.profile]
            let links = LayerAppLinks(layout, profile: position.profile, preferences: preferences)
            let visible = layers.indices.filter { KeypadGeometry.liveLayers.contains($0 + 1) }
            VStack(alignment: .leading, spacing: compact ? 7 : 9) {
                HStack {
                    Text("Layer order").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if compact { Text("On pad \(position.layer)").foregroundStyle(.secondary).font(.caption) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Layer order · On pad \(position.layer)")
                VStack(alignment: .leading, spacing: compact ? 5 : 0) {
                    if compact {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                            ForEach(Array(stride(from: 0, to: visible.count, by: 2)), id: \.self) { start in
                                GridRow {
                                    ForEach(Array(visible[start..<min(start + 2, visible.count)]), id: \.self) { index in
                                        layerRow(index, layers[index], position, links)
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(visible, id: \.self) { index in
                            if index != visible.first { Divider() }
                            layerRow(index, layers[index], position, links).padding(.vertical, 11)
                        }
                    }
                    if visible.count < layers.count {
                        Text("Additional saved layers are in the layer bar.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, compact ? 8 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .reviewGroup()
                if preferences.hasAppLinks || preferences.hasLightingOverrides {
                    if !compact {
                        Text("Device settings").font(.headline).padding(.top, 10).accessibilityAddTraits(.isHeader)
                    }
                    VStack(alignment: .leading, spacing: compact ? 4 : 10) {
                        if preferences.hasAppLinks {
                            switchPolicy
                        }
                        if preferences.hasLightingOverrides {
                            if !compact && preferences.hasAppLinks { Divider() }
                            lighting
                        }
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(compact ? 0 : 13)
                    .background { if !compact { Color.clear.reviewGroup() } }
                }
            }
        }
    }

    private func layerRow(_ index: Int, _ layer: PadLayer, _ position: LayerPosition,
                          _ links: LayerAppLinks) -> some View {
        let id = LayerPosition(profile: position.profile, layer: index + 1)
        let active = id == position
        return HStack(spacing: 9) {
            LayerMarker(layer: layer, active: active)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(id.layer) · \(layer.name)").fontWeight(active ? .semibold : .regular)
                if preferences.hasAppLinks {
                    let name = links.name(at: id)
                    if links.conflicts.contains(id) {
                        Text("Duplicate · skipped").font(.caption).foregroundStyle(.orange)
                    } else if preferences.appChoice(at: id) != .input || (name != nil && name != layer.name) {
                        Text(name ?? "No app").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if active && !compact {
                Text("On pad").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
        }
        .font(compact ? .callout : .body)
        .accessibilityElement(children: .combine)
        .help(layer.name)
    }

    @ViewBuilder private var switchPolicy: some View {
        if compact && preferences.followApplications && preferences.focusLinkedApplications {
            Text("Follow linked apps · Focus running apps on layer changes")
        } else {
            if preferences.followApplications { Label("Follow linked apps", systemImage: "arrow.right.square") }
            if preferences.focusLinkedApplications {
                Label("Focus running apps on layer changes", systemImage: "macwindow")
            }
        }
    }

    private var lighting: some View {
        let keysOnly = preferences.bluetoothGlow == .device && preferences.usbGlow == .device
        let layout = compact && keysOnly ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        return layout {
            Text(keysOnly ? "Key lights" : "Pad lighting").fontWeight(.medium)
            ForEach([Transport.bluetooth, .usb], id: \.self) { transport in
                let keys = preferences.keyLighting(for: transport)
                let glow = preferences.glow(for: transport)
                if keysOnly {
                    Text("\(transport.rawValue) · \(keys.title)").foregroundStyle(.secondary)
                } else if keys != .off || glow != .device {
                    Text("\(transport.rawValue) · \(glow.title) · Key lights \(keys.title)").foregroundStyle(.secondary)
                }
            }
        }
    }
}
