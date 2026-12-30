import AppKit

/// Share one Workspace request between physical layer changes and agent keys.
/// Callers separately verify the frontmost process and any provider state.
@MainActor
package enum RunningAppActivation {
    package typealias Open = @MainActor (URL, NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication
    package enum Outcome { case requested, declined, processChanged }

    package static let systemOpen: Open = {
        try await NSWorkspace.shared.openApplication(at: $0, configuration: $1)
    }

    package static func request(_ running: NSRunningApplication, open: Open = systemOpen) async throws -> Outcome {
        let options = configuration()
        try Task.checkCancellation()
        guard let url = running.bundleURL, url.isFileURL, !running.isTerminated,
              NSRunningApplication(processIdentifier: running.processIdentifier) == running else {
            return .processChanged
        }
        // Workspace accepts a URL, not a PID. An exit during the request can
        // reopen that URL. Never treat a replacement as the original process.
        let received: NSRunningApplication
        do {
            received = try await open(url, options)
        } catch {
            try Task.checkCancellation()
            return running.isTerminated ? .processChanged : .declined
        }
        try Task.checkCancellation()
        guard received == running, !running.isTerminated else { return .processChanged }
        return .requested
    }

    package static func configuration() -> NSWorkspace.OpenConfiguration {
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        options.createsNewApplicationInstance = false
        options.allowsRunningApplicationSubstitution = false
        options.promptsUserIfNeeded = false
        options.addsToRecentItems = false
        return options
    }
}
