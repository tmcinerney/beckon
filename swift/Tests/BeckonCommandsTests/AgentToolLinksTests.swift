import Foundation
import Testing
@testable import BeckonCommands

struct AgentToolLinksTests {
    private let files = FileManager.default

    private func withApp(claude: Bool = true, _ run: (AgentToolLinks, URL, URL) throws -> Void) throws {
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let app = home.appendingPathComponent("Applications/Beckon's Preview.app")
        if claude { try files.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true) }
        let tools = AgentToolLinks(app: app, home: home)
        try files.createDirectory(at: tools.command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: tools.skill, withIntermediateDirectories: true)
        try Data("version one".utf8).write(to: tools.command)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools.command.path)
        try Data("skill".utf8).write(to: tools.skill.appendingPathComponent("SKILL.md"))
        try run(tools, home, app)
    }

    @Test func installsLinksThatFollowAppUpgradesAndCanBeRemovedIdempotently() throws {
        try withApp { tools, home, app in
            #expect(tools.status().missing.count == 3)
            try tools.install()
            try tools.install()
            #expect(tools.status().complete)
            let linked = home.appendingPathComponent(".local/bin/beckonctl")
            #expect(try AgentToolLinks.bundled(with: linked).command == tools.command)
            #expect(try String(contentsOf: linked, encoding: .utf8) == "version one")
            let backup = home.appendingPathComponent("backup.app")
            try files.moveItem(at: app, to: backup)
            try files.copyItem(at: backup, to: app)
            try Data("two".utf8).write(to: tools.command)
            #expect(try String(contentsOf: linked, encoding: .utf8) == "two")
            for folder in [".agents", ".claude"] {
                let path = home.appendingPathComponent(folder + "/skills/beckon-swift/SKILL.md")
                #expect(try String(contentsOf: path, encoding: .utf8) == "skill")
            }
            try tools.remove()
            try tools.remove()
            #expect(tools.status().missing.count == 3)
            #expect(files.isExecutableFile(atPath: tools.command.path))
        }
    }

    @Test func respectsExistingContentIncludingBrokenLinksAndReplacements() throws {
        try withApp { tools, home, _ in
            let conflict = home.appendingPathComponent(".claude/skills/beckon-swift")
            try files.createDirectory(at: conflict.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: conflict.path, withDestinationPath: "/missing")
            #expect(throws: AgentToolLinks.Problem.self) { try tools.install() }
            #expect(tools.status().linked.isEmpty)
            #expect(try files.destinationOfSymbolicLink(atPath: conflict.path) == "/missing")
            try files.removeItem(at: conflict)
            try tools.install()
            try files.removeItem(at: conflict)
            try Data("existing".utf8).write(to: conflict)
            try tools.remove()
            #expect(try String(contentsOf: conflict, encoding: .utf8) == "existing")
            #expect(tools.status().conflicts == ["~/.claude/skills/beckon-swift"])
        }
    }

    @Test func skipsAbsentClaudeAndSharesASingleAgentDirectory() throws {
        try withApp(claude: false) { tools, home, app in
            try tools.install()
            let claude = home.appendingPathComponent(".claude")
            #expect(!files.fileExists(atPath: claude.path))
            try files.createSymbolicLink(at: claude, withDestinationURL: home.appendingPathComponent(".agents"))
            let shared = AgentToolLinks(app: app, home: home)
            #expect(shared.links.count == 2)
            try shared.remove()
            #expect(try files.destinationOfSymbolicLink(atPath: claude.path) == home.appendingPathComponent(".agents").path)
        }
    }

    @Test func refusesStandaloneHelpersAndIncompleteBundles() throws {
        try withApp { tools, home, _ in
            #expect(throws: AgentToolLinks.Problem.self) {
                _ = try AgentToolLinks.bundled(with: home.appendingPathComponent("beckonctl"))
            }
            try files.removeItem(at: tools.skill)
            #expect(throws: AgentToolLinks.Problem.self) { try tools.install() }
            #expect(tools.status().linked.isEmpty)
        }
        #expect(throws: CommandRequest.Problem.self) {
            _ = try CommandRequest(arguments: ["tools", "install"], terminalEnvironment: [:])
        }
    }
}
