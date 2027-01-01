import BeckonActions
import Foundation

extension RexTarget {
    package var title: String {
        switch program.lowercased() {
        case "omp": return "Oh My Pi"
        case "chatgpt": return "ChatGPT"
        default:
            guard program.wholeMatch(of: /[\p{L}\p{N}]+(?:[-_.][\p{L}\p{N}]+)*/) != nil else { return "Rex agent" }
            let words = program.split { $0 == "-" || $0 == "_" || $0.isWhitespace }
            return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
    }
}

/// Names are for one discovery snapshot only. Routing, saved pins and
/// activity still use the complete verified target, even when names match.
struct RexPaneNames {
    struct Name {
        let title: String?
        let detail: String
    }
    private struct Group: Hashable {
        let title: String
        let detail: String
    }
    private var names: [RexTarget: Name] = [:]

    init(panes: [RexPane]) {
        let entries = panes.map { (pane: $0, name: Self.name(for: $0)) }
        let matching = Dictionary(grouping: entries) { entry in
            Group(title: (entry.name.title ?? entry.pane.target.title).lowercased(),
                  detail: entry.name.detail.lowercased())
        }
        for entries in matching.values {
            for (index, entry) in entries.sorted(by: { $0.pane.target.blockID < $1.pane.target.blockID }).enumerated() {
                let detail = entries.count == 1 ? entry.name.detail : "\(entry.name.detail) · Pane \(index + 1)"
                names[entry.pane.target] = Name(title: entry.name.title, detail: detail)
            }
        }
    }

    subscript(pane: RexPane) -> Name { names[pane.target] ?? Self.name(for: pane) }

    private static func name(for pane: RexPane) -> Name {
        let title = [pane.label, pane.programTitle, pane.terminalTitle].lazy
            .compactMap { friendlyText($0, for: pane.target) }.first
        var parts = [String]()
        for raw in [pane.session, pane.window] {
            guard let part = friendlyText(raw, for: pane.target),
                  title?.caseInsensitiveCompare(part) != .orderedSame,
                  !parts.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) else { continue }
            parts.append(part)
        }
        return Name(title: title, detail: parts.isEmpty ? "Rex" : parts.joined(separator: " · "))
    }

    private static func friendlyText(_ raw: String?, for target: RexTarget) -> String? {
        guard let raw, raw.utf8.count <= 320 else { return nil }
        let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let generic = ["shell", "terminal", "session", "window", "block", "pane",
                       target.title.lowercased(), target.program.lowercased()]
        guard !name.isEmpty, !generic.contains(name.lowercased()),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !name.contains(where: { "/\\\u{60}".contains($0) }), !name.hasPrefix("~"),
              name.firstMatch(of: /(?i)\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b/) == nil,
              name.wholeMatch(of: /(?i)(?:(?:session|window|block|pane) )?[0-9a-f]{8}/) == nil,
              name.firstMatch(of: /(?:^| )(?:(?:-{1,2}[a-zA-Z])|(?:[a-zA-Z_][a-zA-Z_0-9]*=))/) == nil
        else { return nil }
        // Terminal titles may be the running shell command or executable.
        let executables = ["bash", "zsh", "fish", "sh", "env", "sudo", "exec", "cd", "ssh",
                           "claude", "claude-code", "codex", "omp", "pi", "antigravity",
                           "git", "nix", "node", "npm", "bun", "python", "python3"]
        guard let first = name.split(separator: " ").first,
              first != target.program[...], !executables.contains(String(first)) else { return nil }
        return String(name.prefix(80))
    }
}
