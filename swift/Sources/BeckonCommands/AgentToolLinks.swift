import Darwin
import Foundation

/// Client-side installation only. The command socket has no file-management
/// operations. Links follow future replacements at the same app location.
package struct AgentToolLinks: Sendable {
    package struct Link: Sendable, Equatable {
        let destination: URL
        let target: URL
        package let label: String
    }

    package struct Status: Sendable, Equatable {
        package let linked: [String]
        package let missing: [String]
        package let conflicts: [String]

        package var complete: Bool { missing.isEmpty && conflicts.isEmpty }
        package var message: String {
            if !conflicts.isEmpty { return "Already in use by something else: " + conflicts.joined(separator: ", ") }
            if complete { return "Installed for this Mac account." }
            return linked.isEmpty ? "Not installed." : "Missing links: " + missing.joined(separator: ", ")
        }
    }

    enum Problem: LocalizedError {
        case missingBundle, conflict(String)
        var errorDescription: String? {
            switch self {
            case .missingBundle: "Use the helper bundled with Beckon."
            case .conflict(let path): "Kept the existing item at \(path). Choose a different location for it before installing."
            }
        }
    }

    package let links: [Link]
    package let command: URL
    package let skill: URL

    package init(app: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let command = app.appendingPathComponent("Contents/Helpers/beckonctl", isDirectory: false)
        let skill = app.appendingPathComponent("Contents/Resources/skills/beckon-swift", isDirectory: true)
        self.command = command
        self.skill = skill
        func link(_ name: String, _ target: URL) -> Link {
            Link(destination: home.appendingPathComponent(name, isDirectory: false), target: target, label: "~/" + name)
        }
        var items = [link(".local/bin/beckonctl", command), link(".agents/skills/beckon-swift", skill)]
        let claude = home.appendingPathComponent(".claude", isDirectory: true)
        let shared = home.appendingPathComponent(".agents/skills", isDirectory: true)
        if FileManager.default.fileExists(atPath: claude.path),
           claude.appendingPathComponent("skills", isDirectory: true).resolvingSymlinksInPath() != shared.resolvingSymlinksInPath() {
            items.append(link(".claude/skills/beckon-swift", skill))
        }
        links = items
    }

    package static func bundled(with executable: URL) throws -> Self {
        let path = executable.resolvingSymlinksInPath()
        let app = path.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let tools = Self(app: app)
        guard app.pathExtension == "app", path.path == tools.command.path else { throw Problem.missingBundle }
        return tools
    }

    private func matches(_ link: Link) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: link.destination.path)) == link.target.path
    }

    package func status() -> Status {
        var linked = [String](), missing = [String](), conflicts = [String]()
        for link in links {
            var info = stat()
            if matches(link) { linked.append(link.label) }
            else if lstat(link.destination.path, &info) != 0 && errno == ENOENT { missing.append(link.label) }
            else { conflicts.append(link.label) }  // Includes unrelated dangling links.
        }
        return .init(linked: linked, missing: missing, conflicts: conflicts)
    }

    package func install() throws {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: command.path),
              files.isReadableFile(atPath: skill.appendingPathComponent("SKILL.md").path) else {
            throw Problem.missingBundle
        }
        if let conflict = status().conflicts.first { throw Problem.conflict(conflict) }
        var created = [Link]()
        do {
            for link in links where !matches(link) {
                try files.createDirectory(at: link.destination.deletingLastPathComponent(),
                                          withIntermediateDirectories: true)
                try files.createSymbolicLink(atPath: link.destination.path, withDestinationPath: link.target.path)
                created.append(link)
            }
        } catch {
            for link in created where matches(link) { _ = unlink(link.destination.path) }
            throw error
        }
    }

    package func remove() throws {
        for link in links where matches(link) {
            if unlink(link.destination.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}
