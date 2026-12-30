import Combine
import Foundation
import BeckonActions

@MainActor
package final class BindingService: ObservableObject {
    package enum Result: Equatable {
        case switching(String), focused(String), selectedInBackground(String), completed(String), submitted(String)
        case failed(String), held, busy, requires(BindingGesture)
        case holding(String), released(String)
    }

    /// A normal tap on this pad can last 390 ms. The test panel uses the
    /// same cutoff for an assigned key. A long press fires only on release.
    package static let tapLimit = BindingGesture.holdMilliseconds
    package static let maximumHoldMinutes = 10
    package struct Assignment: Identifiable, Sendable {
        package let id: PhysicalKey
        let reviewID: UUID
        let gesture: BindingGesture
        let operation: AvailableAction
        var target: ActionReference { operation.id }
    }

    var onSafetyRelease: (() -> Void)?
    var onIndicatorsChanged: (() -> Void)?
    var onActionCompleted: ((Assignment) -> Void)?
    @Published package private(set) var active: [Assignment] = [] {
        didSet { onIndicatorsChanged?() }
    }
    @Published package private(set) var result: Result? {
        didSet { if let result { outcomes.record(result) } }
    }
    @Published package private(set) var releaseNotice: String?

    package func dismissNotice() { releaseNotice = nil }
    @Published package private(set) var heldKey: PhysicalKey? {
        didSet { if heldKey != oldValue { onIndicatorsChanged?() } }
    }
    package var enabled: Bool { !active.isEmpty }

    private(set) var library: ActionLibrary
    package var picker: BindingPicker { BindingPicker(library: library) }
    private var gesture = ReleaseGesture()
    private var hold: HeldOutput?
    // A review carries executable options. It belongs to exactly one
    // service generation, even across monitors with identical preferences.
    private(set) var epoch = UUID()
    private(set) var job: Task<Void, Never>?

    private let holdTimer: ContactTimer

    private let outcomes: SessionOutcomes

    init(library: ActionLibrary, holdTimer: ContactTimer, outcomes: SessionOutcomes) {
        self.outcomes = outcomes
        self.library = library
        self.holdTimer = holdTimer
    }

    func replaceLibrary(_ library: ActionLibrary) {
        pause()
        self.library = library
    }

    package func descriptor(for target: ActionReference) -> ActionDescriptor? { library.descriptor(for: target) }
    package func trigger(for target: ActionReference) -> ActionTrigger? { library.trigger(for: target) }
    package func title(for target: ActionReference) -> String {
        active.first { $0.target == target }?.operation.choice.displayTitle ?? library.title(for: target)
    }
    package func providerName(for target: ActionReference) -> String { library.name(for: target) }
    package func discover(only providers: Set<ActionID>? = nil, resolving pins: [KeyBinding] = []) async throws -> [ActionGroup] {
        try await library.discover(only: providers, resolving: Set(pins.map(\.target))).groups
    }

    func enable(_ review: BindingReview) {
        guard review.epoch == epoch, review.count > 0 else { return }
        interrupt()
        active = review.rows.compactMap { row in
            row.operation.map { Assignment(id: row.id, reviewID: review.epoch, gesture: row.pin.gesture, operation: $0) }
        }
    }

    package func pause() {
        interrupt()
        if enabled { active = [] }
    }

    /// Never replay an in-flight action after a layer change. A command a provider
    /// has already accepted can complete, so don't claim a successful undo.
    func interrupt() {
        epoch = UUID()
        gesture.cancel()
        // Cancellation cannot retract a command already submitted. Keep the
        // slot busy until its task actually returns, even across a layer cycle.
        job?.cancel()
        if result != nil { result = nil }
        releaseHold(interrupted: true)
    }

    typealias Admission = @MainActor (PhysicalKey?) async -> Bool

    func receive(_ edge: ContactTransition, at time: Int, permitted: @escaping Admission) {
        guard enabled else { return }
        if let hold {
            switch edge {
            case .up(let key) where key == hold.assignment.id:
                releaseHold(interrupted: false)
            default:
                releaseHold(interrupted: true)
            }
            return
        }
        let assignments = active
        if case .down(let key) = edge, let match = assignments.first(where: { $0.id == key }),
           case .hold(let start) = match.operation.operation {
            gesture.cancel()
            guard job == nil else { result = .busy; return }
            beginHold(match, start: start, permitted: permitted)
            return
        }
        let event = gesture.receive(edge, at: time, busy: job != nil) { key in
            assignments.first { $0.id == key }?.gesture
        }
        switch event {
        case .busy: result = .busy
        case .tooLong: result = .held
        case .requires(let gesture): result = .requires(gesture)
        case .run(let key):
            if let match = assignments.first(where: { $0.id == key }) {
                dispatch(match) { await permitted(nil) }
            }
        case nil: break
        }
    }

    private func beginHold(_ assignment: Assignment,
                           start: @escaping @MainActor @Sendable () throws -> ActionRelease,
                           permitted: @escaping Admission) {
        let pending = HeldOutput(assignment: assignment)
        hold = pending
        result = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer { self.job = nil }
            guard !Task.isCancelled, self.hold === pending else { return }
            let allowed = await permitted(assignment.id)
            guard !Task.isCancelled, self.hold === pending else { return }
            guard allowed else {
                self.hold = nil
                self.result = .failed("Shortcut skipped. Check the connection and active layer.")
                return
            }
            do {
                let release = try start()
                guard self.hold === pending else { try release(); return }
                pending.release = release
                self.guardDuration(of: pending)
                self.heldKey = assignment.id
                self.result = .holding(self.title(for: assignment.target))
            } catch {
                self.hold = nil
                self.fail(assignment, error: error)
            }
        }
    }

    /// A missing final up need not be accompanied by a disconnect. Bound a
    /// posted hold independently of the layer, device traffic and key tests.
    private func guardDuration(of pending: HeldOutput) {
        let deadline = Int(ProcessInfo.processInfo.systemUptime * 1_000) + Self.maximumHoldMinutes * 60_000
        holdTimer.schedule(at: deadline) { [weak self, weak pending] in
            guard let self, let pending, self.hold === pending else { return }
            self.pause()
            self.onSafetyRelease?()
            let reason = "\(Self.maximumHoldMinutes)-minute safety limit. Bindings paused. Release the key."
            self.releaseNotice = [reason, self.releaseNotice].compactMap { $0 }.joined(separator: " ")
        }
    }

    private func releaseHold(interrupted: Bool) {
        guard let current = hold else { return }
        holdTimer.cancel()
        hold = nil
        heldKey = nil
        job?.cancel()
        let assignment = current.assignment
        guard let release = current.takeRelease() else {
            if !interrupted { result = .failed("Released before the shortcut was ready. No shortcut sent.") }
            return
        }
        do {
            try release()
            if interrupted { outcomes.releasedOnInterruption() }
            if let reminder = assignment.operation.releaseReminder {
                releaseNotice = reminder
            } else if interrupted {
                releaseNotice = "Hold interrupted. Check \(providerName(for: assignment.target)) to make sure it stopped."
            }
            result = interrupted ? nil : .released(title(for: assignment.target))
        } catch {
            releaseNotice = error.localizedDescription
            fail(assignment, error: error)
        }
    }

    private func fail(_ assignment: Assignment, error: Error) {
        // A late failure can only withdraw the approval that started it.
        guard active.contains(where: { $0.reviewID == assignment.reviewID }) else { return }
        if (error as? any TransientActionError)?.transient != true {
            let isolated = (error as? any TargetSpecificActionError)?.isTargetSpecific == true
                || library.failuresAreTargetSpecific(for: assignment.target)
            active.removeAll { isolated ? $0.target == assignment.target : $0.target.action == assignment.target.action }
        }
        result = .failed(error is CancellationError
            ? "The last action couldn’t be verified. Check the app before enabling it again."
            : error.localizedDescription)
    }

    private func dispatch(_ assignment: Assignment, permitted: @escaping @MainActor () async -> Bool) {
        let option = assignment.operation
        let title = self.title(for: option.id)
        let generation = epoch
        result = .switching(title)
        job = Task { [weak self] in
            guard let self else { return }
            defer { self.job = nil }
            guard !Task.isCancelled, self.epoch == generation else { return }
            let allowed = await permitted()
            guard !Task.isCancelled, self.epoch == generation else { return }
            guard allowed else {
                self.result = .failed("Tap skipped. Check the connection and active layer.")
                return
            }
            do {
                guard case .tap(let perform) = option.operation else { return }
                let outcome = try await perform()
                guard !Task.isCancelled, self.epoch == generation else { return }
                self.result = switch outcome {
                case .focused: .focused(title)
                case .selectedInBackground: .selectedInBackground(title)
                case .completed: .completed(title)
                case .submitted: .submitted(title)
                }
                self.onActionCompleted?(assignment)
            } catch {
                self.fail(assignment, error: error)
            }
        }
    }
}

/// The service closes this synchronously on every normal exit. Retiring an
/// owner before a teardown callback must not leave a synthetic key pressed.
@MainActor
private final class HeldOutput {
    let assignment: BindingService.Assignment
    var release: ActionRelease?

    init(assignment: BindingService.Assignment) { self.assignment = assignment }

    func takeRelease() -> ActionRelease? {
        defer { release = nil }
        return release
    }

    deinit {
        if let release { Task { @MainActor in try? release() } }
    }
}
