import CreatorMicroMonitor
import SwiftUI

/// Read-only presentation of the exact choices resolved for this review.
@MainActor
struct ReviewAssignments: View {
    let review: BindingReview
    let layout: InputLayout?
    let bindings: BindingService
    private let layerWidth: CGFloat = 88
    private let keyWidth: CGFloat = 60
    private let gestureWidth: CGFloat = 78

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Key assignments").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("Layer").frame(width: layerWidth, alignment: .leading)
                    Text("Key").frame(width: keyWidth)
                    Text("Action").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Gesture").frame(width: gestureWidth, alignment: .trailing)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.primary.opacity(0.045)).accessibilityHidden(true)
                ForEach(review.rows) { row in
                    Divider().padding(.horizontal, 12)
                    assignment(row)
                }
            }
            .reviewGroup()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func assignment(_ row: BindingReview.Row) -> some View {
        let gesture = row.pin.gestureLabel(using: bindings.descriptor(for: row.pin.target))
        let layer = "\(row.id.position.layer) · \(row.layer)"
        let detail = row.option?.detail ?? "Unavailable · skipped"
        let label = "\(layer), \(row.pin.keyLabel) · \(gesture), \(row.title), \(row.providerName), \(detail)"
        return HStack(spacing: 12) {
            HStack(spacing: 8) {
                if let layer = layout?[row.id.position] { LayerMarker(layer: layer) }
                Text(row.layer).font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: layerWidth, alignment: .leading)
            Text(row.pin.keys.map(String.init).joined(separator: " + "))
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .padding(.horizontal, 6).frame(minWidth: 27, minHeight: 25)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.12)))
                .frame(width: keyWidth)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).fontWeight(.medium)
                if row.option == nil {
                    Label("Unavailable · skipped", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                } else {
                    Text(secondaryTitle(row, detail: detail))
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(gesture).foregroundStyle(.secondary).font(.callout)
                .multilineTextAlignment(.trailing).frame(width: gestureWidth, alignment: .trailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isStaticText)
        .help(row.option?.help ?? "Action unavailable")
    }

    private func secondaryTitle(_ row: BindingReview.Row, detail: String) -> String {
        // A global shortcut may repeat the chord in both the title and detail.
        let separator = " · "
        if row.title.hasPrefix(row.providerName + separator) { return detail }
        let tail = detail.components(separatedBy: separator).last ?? detail
        guard !detail.isEmpty, !row.title.hasSuffix(separator + tail), row.providerName != detail else { return row.providerName }
        return "\(row.providerName) · \(detail)"
    }
}

struct ReviewGuidance: View {
    let review: BindingReview

    private var instructions: [String] {
        var messages = review.disclosures
        messages += Set(review.rows.compactMap { $0.option?.instructions?.guidance }).sorted()
        if review.rows.contains(where: { $0.option?.trigger == .hold }) {
            messages.append("After \(BindingService.maximumHoldMinutes) minutes, Beckon releases a held shortcut and pauses bindings. Check the app to confirm recording stopped.")
        }
        if review.unavailable.count > 1 { messages += review.unavailable }
        return messages
    }

    var body: some View {
        let messages = instructions
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Label("Before you enable", systemImage: "info.circle").font(.callout.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(messages.enumerated()), id: \.offset) { _, text in
                    Text(text).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension View {
    func reviewGroup() -> some View {
        let border = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return clipShape(border).background(Color(nsColor: .controlBackgroundColor), in: border)
            .overlay(border.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5).allowsHitTesting(false))
    }
}
