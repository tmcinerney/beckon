import CreatorMicroMonitor
import SwiftUI

struct SavedLightEmission: Equatable {
    let rgb: UInt32
    let strength: Double

    var color: Color {
        Color(red: Double((rgb >> 16) & 0xFF) / 255,
              green: Double((rgb >> 8) & 0xFF) / 255,
              blue: Double(rgb & 0xFF) / 255, opacity: strength)
    }
}

extension PadLightingZone {
    var hasSample: Bool { pattern != nil }

    var savedDescription: String {
        switch self {
        case .unknown: return "Unavailable in saved layout"
        case .off: return "Off"
        case .effect(let effect):
            let strength = effect.brightness.formatted(.percent.precision(.fractionLength(0)))
            let details = "\(effect.mode.rawValue.capitalized) · \(strength)"
            if effect.mode != .rainbow {
                return details + String(format: " · #%06X", effect.color)
            }
            return details
        }
    }
}

struct LayerHeading: View {
    let layer: PadLayer
    let position: LayerPosition

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(layer.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("Input layout · \(layer.profile) · Layer \(position.layer)")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct LayerDetails: View {
    let layout: InputLayout
    let position: LayerPosition
    let layer: PadLayer
    var preferences = PadPreferences()
    var openAppSwitching: (() -> Void)?
    var openTools: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top) {
                LayerHeading(layer: layer, position: position)
                Spacer(minLength: 8)
                if let openTools {
                    Button(action: openTools) { Label("Layer tools…", systemImage: "wand.and.stars") }
                        .controlSize(.small).fixedSize()
                        .help("Quick setup, copy bindings from another layer or paste a binding request.")
                }
            }
            Divider()
            let links = LayerAppLinks(layout, profile: position.profile, preferences: preferences)
            let local = preferences.appChoice(at: position) != .input
            let linkedApp = links.name(at: position) ?? (links.conflicts.contains(position) ? "Duplicate link" : "No linked app")
            HStack {
                row(local ? "Linked on this Mac" : "Linked app", linkedApp)
                if let openAppSwitching {
                    Button("Edit app link", action: openAppSwitching)
                        .controlSize(.small).fixedSize()
                }
            }
            if local {
                row("In Input", layout.linkedApplicationName(at: position) ?? "No linked app")
            }
            Divider()
            row("Backlight", layer.lighting.backlight.savedDescription)
            row("Underglow", layer.lighting.underglow.savedDescription)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
