import AppKit
import AppActivation

package enum LayerAppResult: Equatable {
    case focused(String), closed(String), ambiguous(String), declined(String)
}

/// Only process identities cross the timing and preference checks. The
/// system adapter resolves one live copy before asking macOS for focus.
@MainActor
struct LayerAppWorkspace {
    var frontmost: () -> FocusIdentity?
    var running: (String) -> [FocusIdentity]
    var activate: (FocusIdentity) async -> Bool
    var settle: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var poll: () async throws -> Void = { try await Task.sleep(for: .milliseconds(25)) }

    var now: () -> ContinuousClock.Instant = { .now }

    static let inactive = Self(frontmost: { nil }, running: { _ in [] }, activate: { _ in false })

    static let system = Self(
        frontmost: { FocusIdentity.identify(NSWorkspace.shared.frontmostApplication) },
        running: { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { !$0.isTerminated && $0.activationPolicy == .regular }
                .compactMap(FocusIdentity.identify)
        },
        activate: { await requestActivation($0, fromForeground: NSApp?.isActive == true) }
    )

    static func requestActivation(_ target: FocusIdentity, fromForeground: Bool,
                                  open: RunningAppActivation.Open = RunningAppActivation.systemOpen) async -> Bool {
        guard !Task.isCancelled, let app = NSRunningApplication(processIdentifier: target.pid),
              !app.isTerminated, app.activationPolicy == .regular,
              FocusIdentity.identify(app) == target else { return false }
        // Beckon can yield its own focus from the Live picker. A background
        // sensor gesture cannot yield the frontmost app's activation.
        if fromForeground {
            if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
            return app.activate(options: [])
        }
        return (try? await RunningAppActivation.request(app, open: open)) == .requested
    }

    func focus(_ link: LinkedApplication, from initial: FocusIdentity,
               submit: ((FocusIdentity) async -> Bool)? = nil) async -> LayerAppResult? {
        guard !Task.isCancelled, frontmost() == initial else { return nil }
        let candidates = running(link.bundleID).filter {
            $0.bundleID == link.bundleID && (link.path == nil || link.path == $0.path)
        }
        guard let target = candidates.first else { return .closed(link.name) }
        guard candidates.count == 1 else { return .ambiguous(link.name) }
        if target == initial { return .focused(link.name) }
        guard !Task.isCancelled, frontmost() == initial else { return nil }
        let requested = await (submit ?? activate)(target)
        guard !Task.isCancelled else { return nil }
        guard requested else { return .declined(link.name) }

        // Activation is a request. Verify the same process without replaying it.
        for _ in 0..<24 {
            if Task.isCancelled { return nil }
            if frontmost() == target { return .focused(link.name) }
            do { try await poll() } catch { return nil }
        }
        return frontmost() == target ? .focused(link.name) : .declined(link.name)
    }
}

struct ConfirmedLayerChange {
    enum Source: Sendable { case sensor, picker, step, application }
    let source: Source
    let review: MappingReview
}
