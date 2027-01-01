import Foundation
import Security
import ServiceManagement

@MainActor
struct PreviewLoginItem {
    enum State {
        case off, enabled, requiresApproval, unavailable(String)

        var canChange: Bool {
            if case .unavailable = self { return false }
            return true
        }

        var wantsRegistration: Bool {
            switch self {
            case .enabled, .requiresApproval: true
            case .off, .unavailable: false
            }
        }
    }

    let eligibilityProblem: () -> String?
    let status: () -> SMAppService.Status
    let register: () throws -> Void
    let unregister: () throws -> Void
    let openSettings: () -> Void
    private var failedSetting: Bool? = nil

    init(eligibilityProblem: @escaping () -> String?, status: @escaping () -> SMAppService.Status,
         register: @escaping () throws -> Void, unregister: @escaping () throws -> Void,
         openSettings: @escaping () -> Void) {
        self.eligibilityProblem = eligibilityProblem
        self.status = status
        self.register = register
        self.unregister = unregister
        self.openSettings = openSettings
    }

    var state: State {
        if let problem = eligibilityProblem() { return .unavailable(problem) }
        switch status() {
        case .notRegistered: return .off
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .unavailable("Open at Login is unavailable. Open Beckon from a signed app bundle on this Mac.")
        @unknown default: return .unavailable("macOS could not report Beckon’s login item status.")
        }
    }

    var showsSettings: Bool {
        if case .requiresApproval = state { return true }
        return failure != nil
    }

    var guidance: String? {
        switch state {
        case .unavailable(let reason): return reason
        case .requiresApproval: return failure ?? "Approve Beckon in Login Items in System Settings."
        default: return failure
        }
    }

    private var failure: String? {
        guard let failedSetting, state.wantsRegistration != failedSetting else { return nil }
        return failedSetting
            ? "Couldn’t turn on Open at Login. Check Login Items in System Settings and try again."
            : "Couldn’t turn off Open at Login. Check Login Items in System Settings."
    }

    mutating func toggle() {
        let state = state
        guard state.canChange else { return }
        failedSetting = nil
        do {
            if state.wantsRegistration { try unregister() }
            else { try register() }
        } catch {
            failedSetting = !state.wantsRegistration
        }
    }

    static func system(bundle: Bundle = .main) -> Self {
        // Check the running bundle once. Registration and approval are still determined by macOS.
        let problem = registrationProblem(bundle)
        return Self(
            eligibilityProblem: { problem },
            status: { SMAppService.mainApp.status },
            register: { try SMAppService.mainApp.register() },
            unregister: { try SMAppService.mainApp.unregister() },
            openSettings: { SMAppService.openSystemSettingsLoginItems() }
        )
    }

    private static func registrationProblem(_ bundle: Bundle) -> String? {
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        guard url.pathExtension.lowercased() == "app", bundle.bundleIdentifier != nil,
              bundle.executableURL != nil else {
            return "Open a signed Beckon app bundle to use Open at Login."
        }
        guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
              !url.pathComponents.contains("AppTranslocation") else {
            return "Use a signed copy of Beckon from a local folder to use Open at Login."
        }
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            return "Open a signed Beckon app bundle to use Open at Login."
        }
        return nil
    }
}
