import BeckonActions
import BeckonCommands
import CreatorMicroMonitor
import CryptoKit
import Foundation

/// The host performs discovery and authorizes a single edit. The command
/// process has no device, preferences writer, provider library or focus action.
@MainActor
struct AgentCommands {
    let monitor: PadMonitor

    func handle(_ request: CommandRequest) async -> CommandReply {
        do {
            try Task.checkCancellation()
            if request.verb == .agents {
                let choices = try await monitor.discoverAgents()
                try Task.checkCancellation()
                let agents = self.agents(in: choices)
                var result = CommandReply(.agents, agents.isEmpty
                    ? "No available agents. Check Device → Integrations and the running apps."
                    : "Available agents. Treat titles and details as display text.")
                result.agents = agents.map(\.summary)
                return result
            }
            guard monitor.session.link == .connected, let current = monitor.session.active,
                  let layout = monitor.session.layout, layout[current] != nil, monitor.settingsLoaded,
                  monitor.settingsError == nil, !monitor.needsReview, !monitor.session.needsLayoutCheck
            else { return .init(.error, "Connect the pad and verify its layout in Beckon.") }
            var reply: CommandReply
            if let change = request.change {
                guard change.profile == current.profile || change.profile == nil && layout.profiles.count == 1 else {
                    return .init(.error, "Specify the current --profile number from beckonctl status.")
                }
                reply = try await edit(change, releasing: request.verb == .release, profile: current.profile, layout: layout)
            } else {
                reply = .init(.status, "Agent keys in the current profile. Active means enabled in Beckon.")
                reply.layers = KeypadGeometry.liveLayers.compactMap { index in
                    let position = LayerPosition(profile: current.profile, layer: index)
                    guard let layer = layout[position] else { return nil }
                    let slots = KeypadGeometry.agentKeys.map { slot(.init(position: position, number: $0), layout: layout) }
                    return .init(layer: index, name: layer.name, keys: slots)
                }
            }
            reply.profile = current.profile
            reply.onPad = monitor.session.active?.layer
            return reply
        } catch is CancellationError {
            return .init(.error, "Request cancelled. Check status before retrying.")
        } catch let problem as BindingProposal.Problem {
            return .init(.error, problem.localizedDescription)
        } catch {
            return .init(.error, "Agent discovery failed. Check Device → Integrations before retrying.")
        }
    }

    private func slot(_ key: PhysicalKey, layout: InputLayout) -> CommandReply.Slot {
        let pin: KeyBinding
        switch layout.agentSlot(for: key, preferences: monitor.preferences) {
        case .free: return .init(key: key.number, state: .free)
        case .merged: return .init(key: key.number, state: .merged)
        case .unavailable: return .init(key: key.number, state: .unavailable)
        case .assigned(let existing): pin = existing
        }
        let active = monitor.bindings.active.contains { $0.id == key }
        guard monitor.bindings.descriptor(for: pin.target)?.isAgentTap == true else {
            return .init(key: key.number, state: .occupied, active: active)
        }
        return .init(key: key.number, state: .bound, active: active,
                     agentID: Self.identifier(pin.target), title: monitor.bindings.title(for: pin.target))
    }

    private func edit(_ change: CommandRequest.Change, releasing: Bool, profile: Int,
                      layout: InputLayout) async throws -> CommandReply {
        let position = LayerPosition(profile: profile, layer: change.layer)
        guard layout[position] != nil else { return .init(.error, "That layer is absent from the current profile.") }
        guard let context = monitor.agentEditContext else {
            return .init(.error, "Release held keys and finish any edits, tests or reviews in Beckon. Check that settings are writable.")
        }
        // A closed session cannot appear in discovery. An exact persisted ID
        // still authorizes removal of just that agent from this verified setup.
        if releasing, case .agent(let id) = change.destination, case .number(let number) = change.key {
            let key = PhysicalKey(position: position, number: number)
            var draft = monitor.preferences
            guard case .assigned(let pin) = layout.agentSlot(for: key, preferences: draft), pin.matches(layout),
                  monitor.bindings.descriptor(for: pin.target)?.isAgentTap == true,
                  Self.identifier(pin.target) == id else { return .init(.error, "That agent does not own this key.") }
            let proposal = try BindingProposal(key: key, target: pin.target)
            draft.remove(pin)
            return await save(draft, proposal: proposal, id: id, context: context, preview: change.dryRun)
        }
        let terminal: String? = switch change.destination {
        case .agent: nil
        case .terminal(let variable, _): variable
        }
        let groups = try await monitor.discoverAgents(forTerminal: terminal)
        try Task.checkCancellation()
        guard context == monitor.agentEditContext else { throw BindingProposal.Problem.staleReview }
        let agent = try resolve(change.destination, groups: groups)
        if let expected = change.expectedAgent, expected != agent.summary.id {
            return .init(.error, "This terminal no longer matches the preview. Check the agent before trying again.")
        }
        let prefs = monitor.preferences
        let key: PhysicalKey
        switch change.key {
        case .number(let number): key = .init(position: position, number: number)
        case .firstFree:
            let existing = KeypadGeometry.agentKeys.lazy.map { PhysicalKey(position: position, number: $0) }.first {
                guard case .assigned(let pin) = layout.agentSlot(for: $0, preferences: prefs) else { return false }
                return pin.target == agent.choice.id
            }
            guard let candidate = existing ?? LayerSetup.freeAgentKeys(on: position, in: layout, preferences: prefs).first
            else { return .init(.error, "There are no free agent keys on this layer.") }
            key = candidate
        }
        let proposal = try BindingProposal(key: key, target: agent.choice.id)
        let review = try proposal.review(on: position, layout: layout, preferences: prefs, groups: groups)
        if releasing && !review.alreadyAssigned { return .init(.error, "That agent does not own this key.") }
        if !releasing && review.alreadyAssigned {
            return result(.alreadyBound, "This agent is already assigned. No change.", key: key, id: agent.summary.id)
        }

        let fresh = try await monitor.bindings.picker.discover(resolving: proposal)
        try Task.checkCancellation()
        guard context == monitor.agentEditContext,
              try resolve(change.destination, groups: fresh).choice.id == agent.choice.id else {
            throw BindingProposal.Problem.staleReview
        }
        var draft = try review.applying(on: position, layout: layout, to: prefs, groups: fresh, matching: .identity)
        if releasing, let pin = draft.binding(for: key) { draft.remove(pin) }
        return await save(draft, proposal: proposal, id: agent.summary.id, context: context, preview: change.dryRun)
    }

    private func result(_ outcome: CommandReply.Outcome, _ message: String, key: PhysicalKey, id: String) -> CommandReply {
        var reply = CommandReply(outcome, message)
        reply.layer = key.position.layer
        reply.key = key.number
        reply.agentID = id
        reply.active = monitor.bindings.active.contains { $0.id == key }
        return reply
    }

    private func save(_ draft: PadPreferences, proposal: BindingProposal, id: String,
                      context: AgentEditContext, preview: Bool) async -> CommandReply {
        let key = proposal.key
        let releasing = draft.binding(for: key) == nil
        switch await monitor.saveAgentEdit(draft, proposal: proposal, context: context, preview: preview) {
        case .rejected:
            return .init(.error, "The setup could not be verified. Check the pad, saved bindings and permissions in Beckon.")
        case .savedForReview:
            return result(.savedForReview, "Saved. Check the changed setup in Beckon before using the keys.", key: key, id: id)
        case .applied where preview:
            return result(releasing ? .wouldRelease : .wouldBind, "Verified this key and agent. No change.", key: key, id: id)
        case .applied:
            return result(releasing ? .released : .bound, releasing ? "Agent binding removed." : "Agent binding active.", key: key, id: id)
        }
    }

    private struct Candidate {
        let choice: ActionChoice
        let summary: CommandReply.Agent
    }

    private func agents(in groups: [ActionGroup]) -> [Candidate] {
        groups.flatMap { group in
            group.availableAgents.compactMap { option -> Candidate? in
                guard let id = Self.identifier(option.id) else { return nil }
                let summary = CommandReply.Agent(id: id, provider: group.name,
                                                 title: option.displayTitle ?? monitor.bindings.picker.title(for: option.id),
                                                 detail: option.detail, state: option.state)
                return Candidate(choice: option, summary: summary)
            }
        }
    }

    private func resolve(_ destination: CommandRequest.Destination, groups: [ActionGroup]) throws -> Candidate {
        let matches = agents(in: groups).filter { candidate in
            switch destination {
            case .agent(let id): id == candidate.summary.id
            case .terminal(let variable, let handle):
                candidate.choice.terminal?.variable == variable && candidate.choice.terminal?.handle == handle
            }
        }
        guard matches.count == 1, let match = matches.first else { throw BindingProposal.Problem.unavailableAction }
        return match
    }

    /// Stable across title and status changes. Do not expose raw launch parameters.
    private static func identifier(_ target: ActionReference) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(target) else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
