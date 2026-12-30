import Foundation

package struct SettingsSaveDecision {
    package enum Block: Equatable {
        case busy, staleRevision, unchanged, reviewChanged, noLayerSettings, confirmationError
        case conflictingBinding(KeyBinding), managed, keyHeld, changingLayer, layoutChanged, offline
    }

    package enum Outcome: Equatable {
        case write, confirmConnection, blocked(Block)
    }

    package let outcome: Outcome
    let pausesLayerActions: Bool

    init(_ outcome: Outcome, pausesLayerActions: Bool = false) {
        self.outcome = outcome
        self.pausesLayerActions = pausesLayerActions
    }

    package var canSave: Bool {
        if case .blocked = outcome { return false }
        return true
    }
}

/// Owns the loaded preferences and their revision for one monitor. PreferenceIO
/// serializes disk access separately from the main actor and the device queue.
@MainActor
final class SettingsState {
    enum ReadResult {
        case unchanged
        case loaded(changed: Bool)
    }

    enum Failure: Error {
        case changedOnDisk
        case unavailable(String)
    }

    let files: PreferenceIO
    private(set) var snapshot: PadPreferenceStore.Snapshot?
    private var loadedRevision: UInt64 = 0
    private var watcher: Task<Void, Never>?

    var revision: UInt64? { snapshot == nil ? nil : loadedRevision }
    var preferences: PadPreferences {
        guard let snapshot, snapshot.exists else { return .initial }
        return snapshot.preferences
    }

    init(store: PadPreferenceStore, interval: Duration) {
        files = PreferenceIO(store: store, interval: interval)
    }

    deinit { watcher?.cancel() }

    func availableRevision(in session: MonitorSession) -> UInt64? {
        session.capAttributionSuspended ? nil : revision
    }

    func saveDecision(_ draft: PadPreferences, revision proposed: UInt64?, confirming review: MappingReview?,
                      in session: MonitorSession, currentReview: MappingReview?, busy: Bool,
                      hasError: Bool) -> SettingsSaveDecision {
        guard !busy else { return .init(.blocked(.busy)) }
        guard let proposed, proposed == availableRevision(in: session) else {
            return .init(.blocked(.staleRevision))
        }
        if let review {
            guard review == currentReview else { return .init(.blocked(.reviewChanged)) }
            guard draft.hasActiveLayerSettings else { return .init(.blocked(.noLayerSettings)) }
        }
        if let pin = draft.conflictingBinding { return .init(.blocked(.conflictingBinding(pin))) }

        let changed = draft != preferences
        if changed || review == nil, let block = writeBlock(in: session) { return .init(.blocked(block)) }
        let layout = session.layout
        let pausesLayerActions = changed && review == nil
        if draft.needsReview(for: layout) {
            return .init(.blocked(.layoutChanged), pausesLayerActions: pausesLayerActions)
        }
        if (layout == nil || session.control == .layoutChanged), !draft.canSaveOffline(over: preferences) {
            return .init(.blocked(.offline), pausesLayerActions: pausesLayerActions)
        }
        if changed { return .init(.write) }
        guard review != nil else { return .init(.blocked(.unchanged)) }
        guard !hasError else { return .init(.blocked(.confirmationError)) }
        return .init(.confirmConnection)
    }

    private func writeBlock(in session: MonitorSession) -> SettingsSaveDecision.Block? {
        if snapshot?.isReadOnly == true { return .managed }
        if session.keyHeld { return .keyHeld }
        if case .changing = session.control { return .changingLayer }
        return nil
    }

    func read(checking previous: PadPreferenceStore.Snapshot?) async throws(Failure) -> ReadResult {
        let loaded: PadPreferenceStore.Snapshot
        do {
            loaded = try await files.load()
        } catch {
            snapshot = nil
            throw .unavailable(error.localizedDescription)
        }
        // Resuming a listener with an unchanged draft keeps its revision.
        if let previous {
            guard loaded == previous else { throw .changedOnDisk }
            return .unchanged
        }
        let changed = snapshot.map { $0 != loaded } ?? false
        commit(loaded)
        return .loaded(changed: changed)
    }

    func save(_ draft: PadPreferences, replacing previous: PadPreferenceStore.Snapshot) async throws(Failure) {
        do {
            let saved = try await files.save(draft, replacing: previous)
            commit(saved)
        } catch {
            guard await files.matches(previous) else { throw .changedOnDisk }
            throw .unavailable(error.localizedDescription)
        }
    }

    private func commit(_ loaded: PadPreferenceStore.Snapshot) {
        loadedRevision += 1
        snapshot = loaded
    }

    func startWatching(onChange: @escaping @MainActor (UInt64) -> Void) {
        guard watcher == nil, let snapshot, let revision else { return }
        watcher = Task(priority: .utility) { [weak self, files] in
            do { try await files.waitForChange(to: snapshot) } catch { return }
            guard !Task.isCancelled, let self, self.revision == revision else { return }
            self.watcher = nil
            onChange(revision)
        }
    }

    func stopWatching() {
        watcher?.cancel()
        watcher = nil
    }
}
