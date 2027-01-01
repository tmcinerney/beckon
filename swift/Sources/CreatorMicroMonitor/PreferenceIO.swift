import Foundation

/// All regular settings access for one window runs off the main and HID
/// queues. The device's final consent check is independent of this watcher.
actor PreferenceIO {
    nonisolated let store: PadPreferenceStore
    private let interval: Duration

    init(store: PadPreferenceStore, interval: Duration) {
        self.store = store
        self.interval = interval
    }

    func load() throws -> PadPreferenceStore.Snapshot { try store.load() }

    func save(_ draft: PadPreferences, replacing snapshot: PadPreferenceStore.Snapshot) throws -> PadPreferenceStore.Snapshot {
        try store.save(draft, replacing: snapshot)
    }

    func matches(_ snapshot: PadPreferenceStore.Snapshot) -> Bool {
        (try? store.load()) == snapshot
    }

    /// Check immediately on resume, then poll with tolerance. A dotfile may
    /// appear after launch or move through a symlink outside the config tree.
    func waitForChange(to snapshot: PadPreferenceStore.Snapshot) async throws {
        while !Task.isCancelled, matches(snapshot) {
            try await Task.sleep(for: interval, tolerance: .milliseconds(250), clock: .suspending)
        }
        try Task.checkCancellation()
    }
}
