import AppKit
import Security

struct ClaudeProcess: Equatable, Sendable {
    let pid: pid_t
    let started: Date
    let bundleURL: URL
}

@MainActor
struct ClaudeWorkspace {
    let running: @MainActor () -> ClaudeProcess?
    let open: @MainActor (URL, URL) async throws -> ClaudeProcess?

    private static let bundleID = "com.anthropic.claudefordesktop"

    static let system = Self(running: {
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }
        guard candidates.count == 1, let candidate = candidates.first else { return nil }
        return identify(candidate)
    }, open: { url, bundleURL in
        // Workspace targets the reviewed bundle URL. An exit during this request
        // can reopen the app. The caller validates the returned process.
        let app = try await NSWorkspace.shared.open([url], withApplicationAt: bundleURL,
                                                    configuration: configuration())
        return identify(app)
    })

    static func configuration() -> NSWorkspace.OpenConfiguration {
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        options.createsNewApplicationInstance = false
        options.allowsRunningApplicationSubstitution = false
        options.promptsUserIfNeeded = false
        options.addsToRecentItems = false
        return options
    }

    private static func identify(_ app: NSRunningApplication) -> ClaudeProcess? {
        let pid = app.processIdentifier
        guard pid > 0, app.bundleIdentifier == bundleID, app.activationPolicy == .regular, app.isFinishedLaunching,
              let started = app.launchDate, let bundleURL = app.bundleURL, bundleURL.isFileURL,
              isOfficial(pid), !app.isTerminated, NSRunningApplication(processIdentifier: pid) == app
        else { return nil }
        return ClaudeProcess(pid: pid, started: started, bundleURL: bundleURL)
    }

    private static func isOfficial(_ pid: pid_t) -> Bool {
        // Anthropic’s published macOS code requirement binds the bundle to its Developer ID.
        let expression = """
            identifier "\(bundleID)" and anchor apple generic \
            and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
            and certificate leaf[subject.OU] = Q6L2SF6YDW
            """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
