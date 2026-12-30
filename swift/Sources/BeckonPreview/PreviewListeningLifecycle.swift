import AppKit
import Combine
import CreatorMicroMonitor

@MainActor
struct PreviewLaunchPreferences {
    enum Option: String {
        case startListening = "startListeningAtLaunch"
        case showWindow = "showWindowAtLaunch"
    }

    let read: (Option) -> Bool?
    let write: (Option, Bool) -> Void

    func isEnabled(_ option: Option) -> Bool { read(option) ?? true }

    func toggle(_ option: Option) { write(option, !isEnabled(option)) }

    func shouldListen(arguments: [String]) -> Bool {
        isEnabled(.startListening) && !arguments.contains("--paused")
    }

    func shouldShowWindow(arguments: [String]) -> Bool {
        isEnabled(.showWindow) && !arguments.contains("--hidden")
    }

    static func system(_ defaults: UserDefaults = .standard) -> Self {
        Self(read: { defaults.object(forKey: $0.rawValue) as? Bool },
             write: { defaults.set($1, forKey: $0.rawValue) })
    }
}

/// Workspace notifications can overlap. Keep one pending resume for the
/// listener that was running before the first interruption.
@MainActor
final class PreviewListeningLifecycle: ObservableObject {
    private enum Interruption: Hashable { case sleep, inactiveSession }
    @Published private var interruptions: Set<Interruption> = []
    private var observations: Set<AnyCancellable> = []
    private var launched = false
    private var closing = false
    @Published private(set) var willResume = false
    private let isListening: () -> Bool
    private let start: () -> Void
    private let stop: () -> Void
    private let changed: () -> Void

    convenience init(monitor: PadMonitor, changed: @escaping () -> Void = {}) {
        self.init(isListening: { monitor.session.link.running }, start: monitor.startListening,
                  stop: monitor.stop, changed: changed)
    }

    init(isListening: @escaping () -> Bool, start: @escaping () -> Void, stop: @escaping () -> Void,
         changed: @escaping () -> Void) {
        self.isListening = isListening
        self.start = start
        self.stop = stop
        self.changed = changed
    }

    var suspended: Bool { !interruptions.isEmpty }

    var notice: String? {
        if interruptions.contains(.sleep) { return "Listening paused for sleep" }
        if interruptions.contains(.inactiveSession) { return "Listening paused while this session is inactive" }
        return nil
    }

    func observe(_ center: NotificationCenter) {
        guard !closing, observations.isEmpty else { return }
        add(NSWorkspace.willSleepNotification, .sleep, true, center)
        add(NSWorkspace.didWakeNotification, .sleep, false, center)
        add(NSWorkspace.sessionDidResignActiveNotification, .inactiveSession, true, center)
        add(NSWorkspace.sessionDidBecomeActiveNotification, .inactiveSession, false, center)
    }

    func launch(startAutomatically: Bool) {
        guard !launched, !closing else { return }
        launched = true
        if startAutomatically && !suspended && !isListening() { start() }
    }

    func toggle() {
        guard !closing else { return }
        if suspended {
            willResume = false
            changed()
        } else if isListening() {
            stop()
        } else {
            start()
        }
    }

    func end() {
        closing = true
        willResume = false
        observations.removeAll()
    }

    private func add(_ name: Notification.Name, _ reason: Interruption, _ blocking: Bool, _ center: NotificationCenter) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(reason, blocking: blocking) }
        }
        observations.insert(AnyCancellable { center.removeObserver(token) })
    }

    private func set(_ reason: Interruption, blocking: Bool) {
        guard !closing else { return }
        if blocking {
            let alreadySuspended = suspended
            guard interruptions.insert(reason).inserted else { return }
            if !alreadySuspended && isListening() {
                willResume = true
                stop()
            }
        } else {
            guard interruptions.remove(reason) != nil else { return }
            if !suspended && willResume {
                willResume = false
                if !isListening() { start() }
            }
        }
        changed()
    }
}
