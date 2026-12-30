import BeckonActions
import CreatorMicroMonitor
import SwiftUI

/// Confirm the order and destinations for a new or changed setup. Ordinary
/// verified edits already show the exact key and action beside Save.
@MainActor
struct ReviewBindings: View {
    @ObservedObject var monitor: PadMonitor
    var access = ShortcutAccess.Services.system
    let close: () -> Void
    @State private var review: BindingReview?
    @State private var problem: String?
    @State private var saving = false
    @State private var confirmedOrder: MappingReview?
    @State private var attempt = 0

    private var pendingLayers: Bool {
        monitor.preferences.hasActiveLayerSettings && !monitor.mappingConfirmed && !monitor.needsReview
    }

    private var includeLayers: Bool {
        pendingLayers && confirmedOrder != nil && confirmedOrder == review?.mapping
    }

    private var enableLabel: String {
        if let review, review.count < review.rows.count {
            switch review.count {
            case 0: return "No bindings available"
            case 1: return "Enable 1 available binding"
            default: return "Enable \(review.count) available bindings"
            }
        }
        return pendingLayers && !includeLayers ? "Use keys only" : "Use this setup"
    }

    private var ready: Bool {
        problem == nil && review.map(monitor.canEnable) == true
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 760
            let gutter: CGFloat = wide ? 28 : 18
            let width = max(0, min(proxy.size.width - 2 * gutter, 1_144))
            VStack(spacing: 0) {
                header(wide: wide)
                    .frame(width: width)
                    .padding(.vertical, wide ? 18 : 10)
                Divider()
                if let problem {
                    failure(problem)
                } else if let review {
                    if ready || review.count == 0 {
                        let details = reviewBody(review, width: width, wide: wide)
                            .frame(width: width)
                            .padding(.vertical, wide ? 20 : 10)
                        ScrollView {
                            details.frame(maxWidth: .infinity)
                        }
                        .accessibilityRepresentation { details }
                        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.42))
                    } else {
                        failure("The pad or settings changed. Release all keys and review again.")
                    }
                } else {
                    ProgressView("Checking assigned actions…").controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                footer(wide: wide)
                    .frame(width: width)
                    .padding(.vertical, wide ? 14 : 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(saving)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(saving)
        .task(id: attempt) {
            do {
                let current = try await monitor.prepareBindings()
                try Task.checkCancellation()
                if confirmedOrder != current.mapping { confirmedOrder = nil }
                review = current
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func header(wide: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: wide ? 25 : 19))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Review setup").font(wide ? .title.weight(.semibold) : .title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if wide, let current = monitor.session.active, let layer = monitor.session.layout?[current] {
                    Text("\(layer.profile) · Check the layers and key assignments for this pad.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            if let review, showsAssignments {
                let missing = review.rows.count - review.count
                let title = missing > 0
                    ? "\(review.count) of \(review.rows.count) ready"
                    : (review.count == 1 ? "1 binding ready" : "\(review.count) bindings ready")
                Label(title, systemImage: missing == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(missing == 0 ? Color.green : .orange)
                    .accessibilityLabel(title)
            }
        }
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
            Text(message).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button("Review again", action: retry)
        }
        .frame(maxWidth: 390)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func reviewBody(_ review: BindingReview, width: CGFloat, wide: Bool) -> some View {
        let layers = ReviewLayers(layout: monitor.session.layout, position: monitor.session.active,
                                  preferences: monitor.preferences, compact: !wide)
        let actions = ReviewAssignments(review: review, layout: monitor.session.layout, bindings: monitor.bindings)
        VStack(alignment: .leading, spacing: wide ? 16 : 10) {
            if review.count < review.rows.count {
                missing(review)
            }
            if wide {
                HStack(alignment: .top, spacing: width > 900 ? 24 : 16) {
                    VStack(alignment: .leading, spacing: 18) {
                        actions
                        ReviewGuidance(review: review)
                    }
                    layers.frame(width: min(334, width * 0.345))
                }
            } else {
                layers
                actions
                ReviewGuidance(review: review)
            }
        }
    }

    private var showsAssignments: Bool {
        problem == nil && (ready || review?.count == 0)
    }

    private func footer(wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            if let review, showsAssignments {
                approvals(review).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if !wide || !showsAssignments { Spacer() }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                if let review, review.count < review.rows.count {
                    // Return should not silently skip an unavailable mic.
                    Button(enableLabel, action: enable).disabled(!ready)
                } else {
                    Button(enableLabel, action: enable).disabled(!ready).keyboardShortcut(.defaultAction)
                }
            }
            .fixedSize(horizontal: wide && showsAssignments, vertical: true)
        }
    }

    private func missing(_ review: BindingReview) -> some View {
        let shortcuts = review.rows.filter { $0.option == nil }
            .compactMap { monitor.bindings.descriptor(for: $0.pin.target)?.setup }.filter(\.usesKeystrokes)
        let setup = shortcuts.first { $0.appName != nil } ?? shortcuts.first
        let skipped = review.rows.count - review.count
        return VStack(alignment: .leading, spacing: 5) {
            Label(skipped == 1 ? "1 binding skipped" : "\(skipped) bindings skipped",
                  systemImage: "exclamationmark.triangle")
                .fontWeight(.medium)
            if review.unavailable.count == 1, let message = review.unavailable.first {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let name = setup?.appName {
                Text("Check \(name) and keystroke access, then check again.").foregroundStyle(.secondary)
            } else if setup != nil {
                Text("Check keystroke access, then check again.").foregroundStyle(.secondary)
            } else {
                Text("Check your assignments and running apps, then check again.").foregroundStyle(.secondary)
            }
            if let setup {
                ShortcutAccess(setup: setup, services: access, refresh: retry)
            } else {
                Button("Check again", action: retry).controlSize(.small)
            }
        }
        .font(.callout)
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func approvals(_ review: BindingReview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if pendingLayers {
                Toggle(monitor.preferences.orderConsent, isOn: Binding(
                    get: { includeLayers }, set: { on in
                        confirmedOrder = on ? review.mapping : nil
                    }
                )).toggleStyle(.checkbox)
            }
            if review.canRemember {
                Text(pendingLayers && !includeLayers
                     ? "Keys only works for this connection. Confirm the order to keep the full setup on this Mac."
                     : "Beckon uses these assignments after restart or reconnect when the pad and settings match. Pause bindings to stop.")
                    .foregroundStyle(.secondary)
            } else if let name = review.rows.filter({ $0.option == nil })
                .compactMap({ monitor.bindings.descriptor(for: $0.pin.target) })
                .first(where: { $0.role == .dictation })?.name {
                Text("To include the mic, check \(name) and choose Check again. Skipped bindings prevent automatic resume.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Bindings work with the window closed. Automatic resume needs a verified pad and all assigned actions available.")
                    .foregroundStyle(.secondary)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func retry() {
        problem = nil
        review = nil
        attempt += 1
    }

    private func enable() {
        guard let review, !saving, ready else { return }
        saving = true
        Task {
            let keep = review.canRemember && (!pendingLayers || includeLayers)
            if await monitor.enableBindings(review, includeLayerSettings: includeLayers, remember: keep) {
                close()
            } else {
                problem = monitor.settingsError ?? "Check the pad and settings, release all keys, then review again."
            }
            saving = false
        }
    }
}
