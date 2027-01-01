import Foundation

/// A direct edit is narrower than a settings import. The proof only covers
/// one physical control in an otherwise unchanged, verified setup.
struct KeyEditScope {
    let id = UUID()
    let key: PhysicalKey
    let mapping: MappingReview
    let original: PadPreferences
    let integrations: IntegrationSettings
    let approval: LocalApproval?
    var requiresEditor = true

    func changesOnlyKey(_ draft: PadPreferences) -> Bool {
        var previous = original
        var next = draft
        previous.bindings.removeAll { $0.id == key }
        next.bindings.removeAll { $0.id == key }
        return previous == next && draft != original
    }
}

extension PadMonitor {
    package enum KeySaveResult: Equatable {
        case rejected, savedForReview, applied
    }

    package func openKeyEditor(_ key: PhysicalKey) {
        guard !editing, !openingSettings, !recovery.reviewing else { return }
        keyEdit = scopeForKey(key)
        openSettings()
    }

    func scopeForKey(_ key: PhysicalKey, removingAgent: Bool = false) -> KeyEditScope? {
        guard acceptsLiveActions, !needsReview, !settingsManaged, settingsError == nil,
              recovery.hasStore, let mapping = mappingReview, mapping.position.profile == key.position.profile,
              let layer = session.layout?[key.position], preferences.members(of: key.number).first == key.number,
              layer.rehearsalEligibility(for: key.number, cap: preferences.cap(at: key.number)) == .eligible,
              !preferences.hasActiveLayerSettings || mappingConfirmed else { return nil }
        let pins = profileBindings
        let approval = recovery.current
        // A release only narrows an existing approval. Other closed panes
        // must not prevent it. Additions still require the whole setup active.
        guard pins.isEmpty ? approval == nil : approval != nil && (removingAgent ||
                pins.allSatisfy { pin in bindings.active.contains { $0.id == pin.id && $0.target == pin.target } })
        else { return nil }
        return KeyEditScope(key: key, mapping: mapping, original: preferences,
                            integrations: integrationSettings, approval: approval)
    }

    package func canApplyKeyEdit(_ draft: PadPreferences, key: PhysicalKey, revision: UInt64) -> Bool {
        guard let scope = keyEdit, scope.key == key, revision == settingsRevision,
              scope.requiresEditor ? editing : canAcceptAgentCommand,
              scope.mapping == mappingReview, scope.original == preferences,
              scope.integrations == integrationSettings, recovery.current == scope.approval,
              scope.changesOnlyKey(draft), let layout = session.layout,
              !needsReview, !preferences.hasActiveLayerSettings || mappingConfirmed,
              case .write = settingsSaveDecision(draft, revision: revision).outcome else { return false }
        guard let pin = draft.binding(for: key) else { return true }
        return pin.id == key && pin.matches(layout) && bindings.trigger(for: pin.target) == pin.trigger
    }

    /// A verified editor or agent request changes only one key. Re-resolve every
    /// executable target and check consent against the same connection and file.
    /// Neither discovery nor activation executes a key.
    package func saveKeyEdit(_ draft: PadPreferences, key: PhysicalKey, revision: UInt64,
                             preview: Bool = false) async -> KeySaveResult {
        guard let scope = keyEdit, canApplyKeyEdit(draft, key: key, revision: revision) else { return .rejected }
        guard let pad = await recovery.verifiedPad(on: self, mapping: scope.mapping),
              let layout = session.layout,
              let before = LocalApproval(pad: pad, profile: key.position.profile, layout: layout,
                                         preferences: scope.original, integrations: scope.integrations),
              let expected = LocalApproval(pad: pad, profile: key.position.profile, layout: layout,
                                           preferences: draft, integrations: scope.integrations),
              scope.approval == nil || before == scope.approval, keyEdit?.id == scope.id,
              canApplyKeyEdit(draft, key: key, revision: revision), !Task.isCancelled else {
            if keyEdit?.id == scope.id { keyEdit = nil }
            return .rejected
        }
        if preview { return .applied }
        let retained = Set(bindings.active.map(\.id)).subtracting([key])
        guard await savePreferences(draft, revision: revision) else { return .rejected }
        // A disconnect can invalidate the scope during the disk write.
        // Close this editor even then, but never approve the new connection.
        let valid = keyEdit?.id == scope.id && editing == scope.requiresEditor && scope.mapping == currentMapping(at: revision)
            && preferences == draft && integrationSettings == scope.integrations && !Task.isCancelled
        if scope.requiresEditor, editing, keyEdit == nil || keyEdit?.id == scope.id { setEditing(false) }
        if !scope.requiresEditor, keyEdit?.id == scope.id { keyEdit = nil }
        guard valid else { return reportPausedSave() }
        guard !profileBindings.isEmpty else { return .applied }
        if scope.approval != nil, draft.binding(for: key) == nil {
            // changesOnlyKey proved this is a strict subset. Reuse reconnect's
            // checks so closed sessions stay pinned but cannot run an action.
            recovery.setApproval(expected)
            resumeIfApproved()
            await recovery.job?.value
            guard recovery.current == expected, scope.mapping == currentMapping(at: revision),
                  retained.isSubset(of: bindings.active.map(\.id)) else { return reportPausedSave() }
            return .applied
        }
        guard let review = try? await prepareBindings(), review.canRemember, review.receipt == expected,
              scope.mapping == currentMapping(at: revision), preferences == draft,
              !preferences.hasActiveLayerSettings || mappingConfirmed,
              await enableBindings(review, remember: true) else { return reportPausedSave() }
        return .applied
    }

    private func reportPausedSave() -> KeySaveResult {
        if !editing, !bindings.enabled { recovery.reportSavedKeyWhilePaused() }
        return .savedForReview
    }
}
