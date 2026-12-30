import Foundation

/// One pending callback on the same actor that consumes logical contact transitions.
@MainActor
final class ContactTimer {
    typealias Action = @MainActor @Sendable () -> Void
    typealias Scheduler = @MainActor (Int, @escaping Action) -> Action

    private let enqueue: Scheduler
    private var generation: UInt64 = 0
    private var cancelPending: Action?

    init(enqueue: @escaping Scheduler) {
        self.enqueue = enqueue
    }

    convenience init() {
        self.init { deadline, action in
            let task = Task { @MainActor in
                let now = Int(ProcessInfo.processInfo.systemUptime * 1_000)
                if deadline > now {
                    do { try await Task.sleep(for: .milliseconds(deadline - now), clock: .suspending) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                action()
            }
            return { task.cancel() }
        }
    }

    func schedule(at deadline: Int, action: @escaping Action) {
        cancel()
        let generation = generation
        cancelPending = enqueue(deadline) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.cancelPending = nil
            self.generation += 1
            action()
        }
    }

    func cancel() {
        // An already queued callback can outlive Stop and a new hold on the same key.
        generation += 1
        let cancel = cancelPending
        cancelPending = nil
        cancel?()
    }
}
