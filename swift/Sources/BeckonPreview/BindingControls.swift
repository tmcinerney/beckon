import CreatorMicroMonitor
import BeckonActions
import SwiftUI

struct KeyBindingRow: View {
    let key: PhysicalKey
    let targetTitle: String?
    let descriptor: ActionDescriptor?
    let pin: KeyBinding?
    let indicator: KeyIndicator?
    let missingStatus: Bool
    let enabled: Bool
    let edit: () -> Void

    private var tint: Color {
        guard indicator == .shortcut, let light = indicator?.light(for: pin),
              let sample = light.pattern?.sample(at: 0, elapsed: 0) else { return .accentColor }
        return sample
    }

    private var detail: String? {
        guard targetTitle != nil else { return nil }
        if !enabled { return "Paused" }
        if let indicator { return indicator.label }
        if missingStatus { return "Agent status unavailable" }
        return nil
    }

    private var destination: String {
        guard let targetTitle else { return "Unassigned" }
        guard let providerName = descriptor?.name else { return targetTitle }
        let prefix = providerName + " · "
        return targetTitle.hasPrefix(prefix) ? String(targetTitle.dropFirst(prefix.count)) : targetTitle
    }

    private var action: String {
        guard let pin else { return "Key binding" }
        guard let descriptor else { return "Integration unavailable" }
        return pin.gestureLabel(using: descriptor) + " · " + descriptor.name
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: pin?.gesture == .hold ? "hand.tap" : "bolt")
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(action).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Text(destination).lineLimit(2)
                    .font(.callout).minimumScaleFactor(0.88).truncationMode(.middle).foregroundStyle(.secondary)
                if let detail {
                    Text(detail).font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(indicator == .shortcut ? tint : Color.secondary)
                }
            }
            Spacer(minLength: 4)
            Button(targetTitle == nil ? "Assign…" : "Change…", action: edit)
                .accessibilityLabel("Edit binding for key \(key.number)")
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.075), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct BindingControls: View {
    let bindings: BindingPresentation
    let status: String
    let canConfigure: Bool
    let showEnable: Bool
    let missingTargets: Bool
    let pause: () -> Void
    let review: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: bindings.symbol)
                .foregroundStyle(bindings.enabled ? Color.accentColor : .secondary)
                .accessibilityHidden(true)
            Text(status).fixedSize(horizontal: false, vertical: true).help(status)
                .accessibilityLabel(status)
            Spacer(minLength: 4)
            if bindings.enabled {
                if missingTargets {
                    Button("Review…", action: review).disabled(!canConfigure)
                        .help("Pause active bindings and check all destinations, including skipped actions.")
                }
                Button("Pause bindings", action: pause)
            } else if showEnable {
                Button("Check setup…", action: review)
                    .disabled(!bindings.canReview)
                    .help("Check the assigned keys, destinations and layer order for this connection.")
            }
        }
    }
}
