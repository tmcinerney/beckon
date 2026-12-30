import BeckonCommands
import CreatorMicroMonitor
import Foundation

/// Access belongs to this installation. Importing a layout or editing dotfiles
/// must never opt a Mac into local automation.
@MainActor
final class CommandAccess: ObservableObject {
    static let preference = "allowLocalAgentCommands.v1"
    @Published private(set) var enabled = false
    @Published private(set) var error: String?

    private let defaults: UserDefaults
    private let domain: String
    private let directory: URL?
    private let commands: AgentCommands
    private var server: LocalCommandServer?
    private var generation = UUID()

    init(monitor: PadMonitor, defaults: UserDefaults = .standard,
         domain: String = Bundle.main.bundleIdentifier ?? "sh.trav.beckon.pad-preview", directory: URL? = nil) {
        self.commands = AgentCommands(monitor: monitor)
        self.defaults = defaults
        self.domain = domain
        self.directory = directory
    }

    func restore() {
        // Ignore NSArgumentDomain. A launch argument is not a settings change.
        if defaults.persistentDomain(forName: domain)?[Self.preference] as? Bool == true {
            start()
        }
    }

    func setEnabled(_ requested: Bool) {
        if requested {
            start()
            if enabled { defaults.set(true, forKey: Self.preference) }
        } else {
            stop()
            defaults.removeObject(forKey: Self.preference)
        }
    }

    func stop() {
        generation = UUID()
        enabled = false
        server?.stop()
        server = nil
        error = nil
    }

    private func start() {
        guard server == nil else { return }
        let token = UUID()
        generation = token
        do {
            server = try LocalCommandServer(directory: directory) { [weak self] bytes in
                guard let self, self.enabled, self.generation == token, !Task.isCancelled else {
                    return CommandReply(.error, "Command access is off.").encoded()
                }
                do {
                    let request = try CommandRequest(data: bytes)
                    return await self.commands.handle(request).encoded()
                } catch {
                    return CommandReply(.error, error.localizedDescription).encoded()
                }
            }
            error = nil
            enabled = true
        } catch {
            self.error = error.localizedDescription
            defaults.removeObject(forKey: Self.preference)
        }
    }
}
