import SwiftUI
import BeckonActions
import CreatorMicroMonitor

/// The picker gets descriptions and identifiers only. It has no way to run
/// an action, even when it is editing a currently active key.
struct ActionChoices: View {
    let groups: [ActionGroup]
    let key: PhysicalKey
    @Binding var preferences: PadPreferences
    let layout: InputLayout
    let editable: Bool
    let title: (ActionReference) -> String
    let refresh: () -> Void
    @State private var search = ""
    @State private var entry = EntryDraft()
    @State private var expandedGroups = Set<ActionID>()

    private var pin: KeyBinding? { preferences.binding(for: key) }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if groups.isEmpty {
                message("No actions are available. Check Device → Integrations.")
                Spacer()
            } else {
                if !search.isEmpty || groups.reduce(0, { $0 + $1.options.count }) > 8 {
                    TextField("Find an action or session", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Find an action or session")
                }
                let rows = list.padding(5)
                ScrollView { rows }.accessibilityRepresentation { rows }
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var list: some View {
        let matches = groups.compactMap { group -> (ActionGroup, [ActionChoice])? in
            let all = query.isEmpty || group.name.localizedCaseInsensitiveContains(query)
            let options = all ? group.options : group.options.filter { option in
                (option.displayTitle ?? title(option.id)).localizedCaseInsensitiveContains(query)
                    || option.detail.localizedCaseInsensitiveContains(query)
            }
            return all || !options.isEmpty ? (group, options) : nil
        }
        return VStack(alignment: .leading, spacing: 12) {
            if matches.isEmpty { message("No matching actions. Try a different name.") }
            if preferences.followApplications, matches.contains(where: { group, options in
                group.descriptor.isAgentTap && options.contains { $0.disabledReason == nil }
            }) {
                message("Status follows the assigned session. Focusing another linked app also switches the pad to its layer.")
            }
            ForEach(matches, id: \.0.id) { group, options in
                section(group, options: options)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ group: ActionGroup, options: [ActionChoice]) -> some View {
        let reason = options.compactMap(\.disabledReason).first
        return VStack(alignment: .leading, spacing: 4) {
            Text(group.name).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 7).accessibilityAddTraits(.isHeader)
            if let form = group.descriptor.manualEntry {
                ManualTargetEditor(form: form, descriptor: group.descriptor, draft: $entry) { choice in
                    guard editable, choice.id.action == group.id, choice.trigger == group.descriptor.trigger,
                          preferences.bind(choice, to: key, in: layout) else { return }
                    search = ""
                    refresh()
                }
                .disabled(!editable)
            }
            if options.isEmpty {
                if !group.emptyMessage.isEmpty { message(group.emptyMessage) }
            } else {
                ForEach(options.filter { $0.disabledReason == nil }) { option in actionRow(option) }
                let blocked = options.filter { $0.disabledReason != nil }
                if !blocked.isEmpty {
                    let collapsible = blocked.count > 3 && query.isEmpty
                    let expanded = expandedGroups.contains(group.id)
                    if collapsible {
                        Button {
                            if expanded { expandedGroups.remove(group.id) }
                            else { expandedGroups.insert(group.id) }
                        } label: {
                            Label("\(blocked.count) unavailable", systemImage: expanded ? "chevron.down" : "chevron.right")
                        }
                        .buttonStyle(.link).font(.callout).padding(.horizontal, 6)
                        .accessibilityLabel("\(blocked.count) unavailable in \(group.name)")
                        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    }
                    if !collapsible || expanded {
                        ForEach(blocked) { option in actionRow(option) }
                    }
                    if let reason { message(reason) }
                }
            }
            if (options.isEmpty || reason != nil), group.descriptor.setup.usesKeystrokes {
                ShortcutAccess(setup: group.descriptor.setup, refresh: refresh)
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 7)
    }

    private func actionRow(_ option: ActionChoice) -> some View {
        let name = option.displayTitle ?? title(option.id)
        let others = preferences.bindings.filter {
            $0.id.position == key.position && $0.id != key && $0.target == option.id
        }
        let existing = others.isEmpty ? nil : "Already on " + others.map(\.keyLabel).joined(separator: ", ")
        let selected = pin?.target == option.id && pin?.trigger == option.trigger && pin?.matches(layout) == true
        let state = option.trigger == .hold ? option.gestureLabel : option.state
        return Button {
            guard editable, option.disabledReason == nil else { return }
            preferences.bind(option, to: key, in: layout)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.headline).lineLimit(2).truncationMode(.middle)
                    if !option.detail.isEmpty {
                        Text(option.detail).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if let existing {
                        Text(existing).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 2)
                if !state.isEmpty {
                    Text(state).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(8).background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!editable || option.disabledReason != nil)
        .accessibilityLabel("Assign \(name)")
        .accessibilityValue([option.detail, option.state, existing ?? "", option.disabledReason ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help([existing, option.disabledReason, option.help].compactMap { $0 }.joined(separator: "\n"))
    }
}

private struct EntryDraft {
    var provider: ActionID?
    var name = ""
    var input = ""
}

private struct ManualTargetEditor: View {
    let form: ManualActionEntry
    let descriptor: ActionDescriptor
    @Binding var draft: EntryDraft
    let assign: (ActionChoice) -> Void

    private var validated: ActionChoice? {
        guard draft.provider == descriptor.id, let choice = form.makeChoice(draft.name, draft.input),
              choice.id.action == descriptor.id, choice.trigger == descriptor.trigger,
              choice.disabledReason == nil, choice.id.isValid else { return nil }
        return choice
    }

    var body: some View {
        let expanded = draft.provider == descriptor.id
        VStack(alignment: .leading, spacing: 5) {
            Button {
                draft = EntryDraft(provider: expanded ? nil : descriptor.id)
            } label: {
                Label(form.buttonTitle, systemImage: expanded ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.link).accessibilityLabel(form.buttonTitle)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                TextField("Display name", text: $draft.name)
                TextField(form.placeholder, text: $draft.input).accessibilityLabel(form.prompt)
                Text(form.guidance).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Assign to this key") {
                    if let choice = validated { assign(choice) }
                }.disabled(validated == nil)
            }
        }.textFieldStyle(.roundedBorder).padding(6)
    }
}
