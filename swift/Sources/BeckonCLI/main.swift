import BeckonCommands
import Foundation

let usage = """
beckonctl   Control agent bindings in the open Beckon app

  status
  agents
  tools   (status | install | remove)
  bind    [--profile N] --layer N (--key 1…6 | --first-free) (--here [--expect ID] | --agent ID) [--dry-run]
  release [--profile N] --layer N --key 1…6 (--here [--expect ID] | --agent ID) [--dry-run]

Enable Device → Allow command-line access in Beckon. All results are JSON.
Use the profile number from status for multi-profile pads. Layers start at 1.
--here identifies a local Rex block or Orca terminal. Use --expect with the
agentID from a dry run to reject a changed terminal. For another session,
use the full ID from agents. Existing owners are never replaced.
No command presses a key, switches focus or launches a service.
tools works with the app closed. It manages links to this app’s CLI and skill
under ~/.local/bin, ~/.agents/skills and (when present) ~/.claude/skills.
It never enables command access. Install the app in Applications first.
"""

func finish(_ reply: CommandReply, code: Int32) -> Never {
    let file = code == 0 ? FileHandle.standardOutput : FileHandle.standardError
    file.write(reply.encoded() + Data([0x0a]))
    exit(code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || arguments == ["--help"] || arguments == ["help"] || arguments == ["-h"] {
    print(usage)
    exit(0)
}

// Tools live in this app bundle. Do not send local installation requests to
// another running version, or offer installation over the service socket.
if arguments.first == "tools" {
    guard arguments.count == 2, ["status", "install", "remove"].contains(arguments[1]) else {
        finish(.init(.error, "Use beckonctl tools status, install or remove."), code: 2)
    }
    do {
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let tools = try AgentToolLinks.bundled(with: executable)
        if arguments[1] == "install" { try tools.install() }
        if arguments[1] == "remove" { try tools.remove() }
        let status = tools.status()
        var reply = CommandReply(.status, status.message + " Linked " + String(status.linked.count) + " of " + String(tools.links.count) + ".")
        reply.active = status.complete
        finish(reply, code: 0)
    } catch {
        finish(.init(.error, error.localizedDescription), code: 1)
    }
}

let command: CommandRequest
do {
    // This allowlist belongs to the client. A server or provider cannot
    // request an arbitrary environment value from an agent session.
    let variables: Set<String> = ["REX_BLOCK", "ORCA_TERMINAL_HANDLE"]
    let terminal = ProcessInfo.processInfo.environment.filter { variables.contains($0.key) }
    command = try CommandRequest(arguments: arguments, terminalEnvironment: terminal)
} catch {
    finish(CommandReply(.error, error.localizedDescription), code: 2)
}

do {
    let result = try LocalCommandClient.send(command.encoded())
    let reply = try JSONDecoder().decode(CommandReply.self, from: result)
    switch reply.outcome {
    case .error: finish(reply, code: 1)
    case .savedForReview: finish(reply, code: 3)
    default: finish(reply, code: 0)
    }
} catch {
    var message = error.localizedDescription
    if command.change?.dryRun == false, error as? LocalCommandTransportError != .unavailable {
        message += " Run beckonctl status before retrying the change."
    }
    finish(CommandReply(.error, message), code: 1)
}
