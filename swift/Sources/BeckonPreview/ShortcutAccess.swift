import AppKit
import CoreGraphics
import SwiftUI
import BeckonActions

/// Setup actions live only in the UI. Provider discovery and the service never
/// request permissions, change shortcuts, or launch companion apps automatically.
@MainActor
struct ShortcutAccess: View {
    struct Services {
        var closedApp: (@MainActor () -> URL?)? = nil
        var canPost: @MainActor () -> Bool
        var request: @MainActor () -> Bool
        var open: @MainActor (URL) async throws -> Void

        static let system = Self(
            canPost: { CGPreflightPostEventAccess() },
            request: { CGRequestPostEventAccess() },
            open: { _ = try await NSWorkspace.shared.openApplication(at: $0, configuration: .init()) }
        )
    }

    let setup: ActionSetup
    var services = Services.system
    let refresh: () -> Void
    @State private var explainAccess = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let name = setup.appName, let app = closedApplication {
                    Button("Open \(name)") { openCompanion(at: app, name: name) }
                }
                if !services.canPost() {
                    Button("Review keystroke access…") { explainAccess = true }
                }
                Button("Check again", action: refresh)
            }
            .controlSize(.small)
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .alert("Allow Beckon to send shortcuts?", isPresented: $explainAccess) {
            Button("Ask macOS") {
                if services.request() { refresh() }
                else { message = Self.settingsHint }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("macOS may grant broad control of this Mac. Only approve a build you trust. Global shortcuts go to the whole Mac. App shortcuts target the reviewed foreground app. You can revoke access in Privacy & Security.")
        }
    }

    private static var settingsHint: String {
        let pane: String
        if #available(macOS 27.3, *) { pane = "System & App Protection Override" }
        else if #available(macOS 27.0, *) { pane = "Device Control and Data Access" }
        else { pane = "Accessibility" }
        return "Review Beckon in System Settings → Privacy & Security → \(pane). Return and check again."
    }

    private var closedApplication: URL? {
        if let lookup = services.closedApp { return lookup() }
        return setup.closedApplication()
    }

    private func openCompanion(at expected: URL, name: String) {
        guard let url = closedApplication, url == expected else {
            refresh()
            return
        }
        Task {
            do {
                try await services.open(url)
                refresh()
            } catch {
                message = "Couldn’t open \(name). Open it yourself, then check again."
            }
        }
    }
}
