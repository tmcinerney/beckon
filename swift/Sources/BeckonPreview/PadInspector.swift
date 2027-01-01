import CreatorMicroMonitor
import SwiftUI

enum InspectorSection: String, CaseIterable {
    case key = "Key", layer = "Layer", device = "Device"
}

struct PadInspector<KeyContents: View>: View {
    @ObservedObject var monitor: PadMonitor
    var commandAccess: CommandAccess?
    let device: DevicePresentation
    @Binding var appearance: PadAppearance
    @Binding var section: InspectorSection
    @Binding var trial: LightingTrial
    @Binding var paused: Bool
    let canEdit: Bool
    let configure: (PadSettings.Page) -> Void
    var editor: PadSettings?
    @ViewBuilder let keyContents: () -> KeyContents

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Inspector", selection: $section) {
                ForEach(InspectorSection.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .labelsHidden().pickerStyle(.segmented).disabled(monitor.testKey != nil || editor != nil)
            .padding(.horizontal, 16).padding(.top, 15)
            if let editor {
                editor
            } else {
                ScrollView { contents }
                    .accessibilityRepresentation { contents }
                    .id(section)
            }
        }
        .frame(width: 348)
        .background(Color(nsColor: .controlBackgroundColor))
        .onChange(of: section) { _ in trial = LightingTrial() }
        .onChange(of: device.position) { _ in trial = LightingTrial() }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch section {
            case .key: keyContents()
            case .layer: layerContents
            case .device: deviceContents
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
    }

    @ViewBuilder private var layerContents: some View {
        if let layout = device.layout, let layer = layout[device.position] {
            LayerDetails(layout: layout, position: device.position, layer: layer,
                         preferences: monitor.preferences,
                         openAppSwitching: canEditLayer ? { configure(.appLink) } : nil,
                         openTools: canEditLayer ? { configure(.layerTools) } : nil)
            LightingControls(layer: layer, trial: $trial, paused: $paused)
        }
    }

    private var canEditLayer: Bool {
        canEdit && !monitor.settingsManaged && device.position.bindingRestriction == nil
    }

    @ViewBuilder private var deviceContents: some View {
        Text("Device settings").font(.title2.weight(.semibold))
        Text("These settings apply across all layers on this Mac.")
            .foregroundStyle(.secondary).font(.callout)
        Divider()
        DeviceAppearanceControls(appearance: $appearance)
        Divider()
        item(.layout, "Keycaps", "rectangle.split.2x1", "Merge or separate physical keys.")
        item(.apps, "App switching", "arrow.left.arrow.right", "Choose when apps and layers switch, and review layer order.")
        item(.lights, "Lighting and power", "lightbulb", "Choose key feedback and layer lighting for Bluetooth and USB.")
        item(.integrations, "Integrations", "puzzlepiece.extension", "Choose which apps provide actions.")
        if let commandAccess { CommandAccessSettings(access: commandAccess) }
        Divider()
        Text("Configuration file").font(.headline)
        Text((monitor.settingsURL.path as NSString).abbreviatingWithTildeInPath)
            .textSelection(.enabled).font(.callout.monospaced()).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func item(_ page: PadSettings.Page, _ name: String, _ symbol: String, _ description: String) -> some View {
        Button { configure(page) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.headline)
                    Text(description).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 3)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(12).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityHint(description).disabled(!canEdit)
    }
}
