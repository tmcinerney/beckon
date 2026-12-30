import BeckonCommands
import SwiftUI

struct CommandAccessSettings: View {
    @ObservedObject var access: CommandAccess
    var showTools = true
    var tools = AgentToolLinks.current
    @State private var copied = false
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Allow command-line access", isOn: Binding(get: { access.enabled }, set: access.setEnabled))
                .toggleStyle(.switch).font(.headline)
            Text("While Beckon runs, programs under your Mac account can list agents from enabled integrations and assign or release keys 1–6. They can’t press keys or send shortcuts through this command.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let error = access.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if access.enabled {
                HStack {
                    Button(copied ? "Copied" : "Copy CLI path") {
                        let path = tools.command.path.replacingOccurrences(of: "'", with: "'\\''")
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString("'\(path)'", forType: .string)
                    }
                    .help(tools.command.path)
                    Button("Show agent skill") {
                        NSWorkspace.shared.activateFileViewerSelecting([tools.skill.appendingPathComponent("SKILL.md")])
                    }
                }
                .controlSize(.small)
            }
            if showTools {
                Divider()
                Button { expanded.toggle() } label: {
                    HStack {
                        Label("Agent tools", systemImage: "terminal").font(.headline)
                        Spacer()
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Agent tools")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded { ToolLinkSettings(tools: tools, enabled: access.enabled) }
            }
        }
        .padding(12)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: access.enabled) { _ in copied = false }
    }
}

private extension AgentToolLinks {
    static let current = Self(app: Bundle.main.bundleURL)
}

private struct ToolLinkSettings: View {
    let tools: AgentToolLinks
    let enabled: Bool
    @State private var status: AgentToolLinks.Status?
    @State private var problem: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Link beckonctl and the beckon-swift skill to this app. Links follow updates in the same location.")
                .foregroundStyle(.secondary)
            if let status {
                ForEach(tools.links, id: \.label) { link in
                    let linked = status.linked.contains(link.label)
                    let conflict = status.conflicts.contains(link.label)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: conflict ? "exclamationmark.triangle" : linked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(conflict ? Color.orange : linked ? Color.green : Color.secondary)
                            .accessibilityLabel(conflict ? "In use" : linked ? "Installed" : "Missing")
                        Text(link.label).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if !status.conflicts.isEmpty {
                    Text("Another item uses this path. Beckon leaves it in place.").foregroundStyle(.secondary)
                } else if status.complete && enabled {
                    Text("In a new agent session, ask “Use beckon-swift to show my free keys.”").textSelection(.enabled)
                } else if !enabled {
                    Text("Installing links leaves command-line access off.").foregroundStyle(.secondary)
                }
                HStack {
                    if !status.complete && status.conflicts.isEmpty {
                        Button("Install links") { update(installing: true) }
                    }
                    if !status.linked.isEmpty {
                        Button("Remove links") { update(installing: false) }
                            .help("Remove only links to this app. Keep your assignments and access setting.")
                    }
                    if working { ProgressView().controlSize(.small) }
                }
                .disabled(working).controlSize(.small)
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .task { status = await Task.detached { [tools] in tools.status() }.value }
    }

    private func update(installing: Bool) {
        guard !working else { return }
        working = true
        problem = nil
        Task {
            let result = await Task.detached { [tools] in
                let action = Result { try installing ? tools.install() : tools.remove() }
                return (tools.status(), action)
            }.value
            status = result.0
            if case .failure(let error) = result.1 { problem = error.localizedDescription }
            working = false
        }
    }
}
