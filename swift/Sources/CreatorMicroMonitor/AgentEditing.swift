import BeckonActions
import Foundation

/// Identity of one observed setup. Opening the editor or pausing bindings
/// invalidates discovery results even if the same layer is still on the pad.
package struct AgentEditContext: Equatable, Sendable {
    let mapping: MappingReview
    let epoch: UUID
    let revision: UInt64
    let integrations: IntegrationSettings
}

extension PadMonitor {
    var canAcceptAgentCommand: Bool {
        acceptsLiveActions && !session.keyHeld && bindings.heldKey == nil && bindings.job == nil &&
        !recovery.reviewing && !recovery.checking && !needsReview && settingsError == nil && !settingsManaged
    }

    package var agentEditContext: AgentEditContext? {
        guard canAcceptAgentCommand, let mapping = mappingReview, let revision = settingsRevision else { return nil }
        return AgentEditContext(mapping: mapping, epoch: bindings.epoch, revision: revision, integrations: integrationSettings)
    }

    package func discoverAgents(forTerminal variable: String? = nil) async throws -> [ActionGroup] {
        try await bindings.discover(only: bindings.library.agentActions(forTerminal: variable))
    }

    /// Keep agent access narrower than an inspector edit. A command may only
    /// add a discovered tap to an empty slot, or remove that exact agent.
    package func saveAgentEdit(_ draft: PadPreferences, proposal: BindingProposal, context: AgentEditContext,
                               preview: Bool) async -> KeySaveResult {
        let key = proposal.key
        let previous = preferences.binding(for: key)
        let next = draft.binding(for: key)
        guard keyEdit == nil, agentEditContext == context, var scope = scopeForKey(key, removingAgent: next == nil),
              preferences.members(of: key.number) == [key.number],
              bindings.descriptor(for: proposal.target)?.isAgentTap == true else { return .rejected }

        guard (previous == nil) != (next == nil), (next ?? previous)?.target == proposal.target,
              next == nil || next?.gesture == .tap,
              scope.changesOnlyKey(draft), await permitsLiveAction(scope.mapping),
              keyEdit == nil, agentEditContext == context, !Task.isCancelled else { return .rejected }

        // The inspector and CLI share fingerprint checks, optimistic file
        // replacement and re-approval. No settings window is opened here.
        scope.requiresEditor = false
        keyEdit = scope
        defer { if keyEdit?.id == scope.id { keyEdit = nil } }
        return await saveKeyEdit(draft, key: key, revision: context.revision, preview: preview)
    }
}
