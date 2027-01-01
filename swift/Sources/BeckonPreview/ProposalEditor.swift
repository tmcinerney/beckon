import CreatorMicroMonitor
import SwiftUI

/// Settings owns the draft. This view only requests read-only discovery and
/// replaces that draft after a second, explicit confirmation.
@MainActor
struct ProposalEditor: View {
    let position: LayerPosition
    let layout: InputLayout
    @Binding var preferences: PadPreferences
    let bindings: BindingPicker
    let close: () -> Void

    @State private var input = ""
    @State private var reviewed: (proposal: BindingProposal, value: BindingProposal.Review)?
    @State private var problem: String?
    @State private var pending: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let reviewed {
                reviewSummary(reviewed.value)
            } else {
                pasteForm
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 10) {
                if pending != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking the agent")
                }
                Spacer()
                Button("Back", action: leave)
                if let reviewed {
                    Button("Edit request") {
                        self.reviewed = nil
                        problem = nil
                    }.disabled(pending != nil)
                    if reviewed.value.alreadyAssigned {
                        Button("Done", action: leave)
                    } else {
                        Button("Add to draft") { add(reviewed) }.disabled(pending != nil)
                    }
                } else {
                    Button("Review request", action: reviewInput)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pending != nil)
                }
            }
        }
        .onChange(of: position) { _ in clearReview() }
        .onChange(of: layout.revision) { _ in clearReview() }
        .onDisappear(perform: cancelPending)
    }

    private var pasteForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paste binding request").font(.headline)
            Text("Paste one JSON request from a chat to review its agent and key on this layer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $input)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 88, idealHeight: 118, maxHeight: 148)
                .border(.quaternary)
                .accessibilityLabel("Binding request JSON")
                .disabled(pending != nil)
        }
    }

    private func reviewSummary(_ value: BindingProposal.Review) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review binding request").font(.headline)
            LabeledContent("Agent") { reviewText(value.title) }
            if !value.detail.isEmpty, value.detail != value.title {
                reviewText(value.detail).font(.callout).foregroundStyle(.secondary)
            }
            LabeledContent("Source") { reviewText(value.source) }
            LabeledContent("Layer") {
                reviewText("\(value.profileName) · \(value.key.position.layer) · \(value.layerName)")
            }
            LabeledContent("Key", value: "\(value.key.number)")
            Text(value.alreadyAssigned ? "This agent is already assigned to this key."
                 : "Add the assignment to your draft, then choose Save in Layer tools.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reviewText(_ value: String) -> some View {
        Text(value).lineLimit(2).truncationMode(.middle).help(value)
    }

    private func reviewInput() {
        performCheck {
            let proposal = try BindingProposal(data: Data(input.utf8))
            let groups = try await bindings.discover(resolving: proposal)
            try Task.checkCancellation()
            let value = try proposal.review(on: position, layout: layout, preferences: preferences, groups: groups)
            reviewed = (proposal, value)
        }
    }

    private func add(_ reviewed: (proposal: BindingProposal, value: BindingProposal.Review)) {
        performCheck {
            let groups = try await bindings.discover(resolving: reviewed.proposal)
            try Task.checkCancellation()
            preferences = try reviewed.value.applying(on: position, layout: layout, to: preferences, groups: groups)
            leave()
        }
    }

    private func performCheck(_ check: @escaping @MainActor () async throws -> Void) {
        guard pending == nil else { return }
        problem = nil
        pending = Task {
            do {
                try await check()
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
            }
            if !Task.isCancelled { pending = nil }
        }
    }

    private func clearReview() {
        cancelPending()
        reviewed = nil
        problem = nil
    }

    private func leave() {
        cancelPending()
        close()
    }

    private func cancelPending() {
        pending?.cancel()
        pending = nil
    }
}
