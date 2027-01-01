import BeckonActions
import CreatorMicroMonitor
import SwiftUI

/// Activity phase uses its own glyph so the focus marker can stay distinct.
struct AgentKeyBadge: View {
    let phase: ActionActivity.Phase
    let color: UInt32?
    let side: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(color.map { SavedLightEmission(rgb: $0, strength: 1).color } ?? .white)
            .font(.system(size: max(8, side * 0.145), weight: .bold))
            .padding(.horizontal, max(3, side * 0.07))
            .padding(.vertical, max(1, side * 0.032))
            .background(Color(white: 0.09), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1) }
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch phase {
        case .running: "bolt.fill"
        case .waiting: "exclamationmark"
        case .done: "checkmark"
        case .failed: "xmark"
        case .idle: "minus"
        case .unknown: "questionmark"
        }
    }
}

struct AgentFocusBadge: View {
    let side: CGFloat

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "scope")
            if side >= 48 { Text("Focused") }
        }
        .font(.system(size: max(8, side * 0.13), weight: .bold))
        .foregroundStyle(.white)
        .padding(.horizontal, max(3, side * 0.08))
        .padding(.vertical, max(1, side * 0.032))
        .background(SavedLightEmission(rgb: KeyIndicator.focusColor, strength: 1).color, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1) }
        .accessibilityHidden(true)
    }
}
