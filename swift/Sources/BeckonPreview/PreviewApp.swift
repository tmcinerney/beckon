import AppKit
import BundledIntegrations
import Combine
import CreatorMicroMonitor
import SwiftUI

@main
@MainActor
enum PreviewApp {
    static func main() {
        let app = NSApplication.shared
        let monitor = PadMonitor(providers: BundledIntegrations.native,
                                 integrations: BundledIntegrations.available,
                                 discoverIntegrations: BundledIntegrations.additional)
        let delegate = PreviewDelegate(monitor: monitor)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class PreviewVisibility: ObservableObject {
    @Published var visible = false
    @Published var settingsRequest = 0
    var hasUnsavedChanges = false
}

@MainActor
final class PreviewDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let monitor: PadMonitor
    private let commandAccess: CommandAccess
    private let visibility = PreviewVisibility()
    private let launchPreferences: PreviewLaunchPreferences
    private let arguments: [String]
    private var loginItem: PreviewLoginItem
    private lazy var listening = PreviewListeningLifecycle(monitor: monitor) { [weak self] in
        self?.refreshServiceState()
    }
    private var windowCreated = false
    private lazy var window: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 888, height: 610),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "Beckon"
        window.contentView = NSHostingView(rootView: PreviewWindow(monitor: monitor, visibility: visibility,
            listening: listening, readOffline: { await InputCache.offlinePreview() }, commandAccess: commandAccess))
        window.contentMinSize = NSSize(width: 778, height: 576)
        window.center()
        windowCreated = true
        return window
    }()
    private var status: NSStatusItem?
    private(set) lazy var serviceMenu = makeServiceMenu()
    private var subscriptions: Set<AnyCancellable> = []
    private var menuDetails: [NSMenuItem] = []
    private var serviceLabel: NSMenuItem?
    private var serviceToggle: NSMenuItem?
    private var keyState: NSMenuItem?
    private var retryItem: NSMenuItem?
    private var lastSymbol: String?
    private var loginToggle: NSMenuItem?
    private var loginNotice: NSMenuItem?
    private var loginSettings: NSMenuItem?
    private var startAtLaunch: NSMenuItem?
    private var showAtLaunch: NSMenuItem?
    private var quitting = false
    init(monitor: PadMonitor, launchPreferences: PreviewLaunchPreferences = .system(),
         loginItem: PreviewLoginItem = .system(), arguments: [String] = CommandLine.arguments) {
        self.monitor = monitor
        self.commandAccess = CommandAccess(monitor: monitor)
        self.launchPreferences = launchPreferences
        self.loginItem = loginItem
        self.arguments = arguments
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        listening.observe(NSWorkspace.shared.notificationCenter)
        let showWindow = launchPreferences.shouldShowWindow(arguments: arguments)
        NSApp.setActivationPolicy(showWindow ? .regular : .accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Beckon", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Beckon", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Beckon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let reopen = windowMenu.addItem(withTitle: "Show Beckon", action: #selector(show), keyEquivalent: "1")
        reopen.target = self
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.status = status
        status.button?.image = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "Beckon")
        status.menu = serviceMenu
        if launchPreferences.shouldShowWindow(arguments: arguments) { window.makeKeyAndOrderFront(nil) }
        if let trace = PreviewDiagnostics(arguments: arguments) {
            trace.observe(monitor, subscriptions: &subscriptions) { [weak self] in
                guard let self, self.windowCreated else { return false }
                return self.window.isVisible
            }
        }
        commandAccess.restore()
        listening.launch(startAutomatically: launchPreferences.shouldListen(arguments: arguments))
    }

    private func makeServiceMenu() -> NSMenu {
        let serviceLabel = NSMenuItem()
        serviceLabel.isEnabled = false
        let toggle = NSMenuItem(title: "", action: #selector(toggleService), keyEquivalent: "")
        self.serviceLabel = serviceLabel
        serviceToggle = toggle
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(serviceLabel)
        let keyState = NSMenuItem()
        keyState.isEnabled = false
        self.keyState = keyState
        menu.addItem(keyState)
        for _ in 0..<4 {
            let detail = NSMenuItem()
            detail.isEnabled = false
            detail.isHidden = true
            menu.addItem(detail)
            menuDetails.append(detail)
        }
        menu.addItem(.separator())
        toggle.target = self
        menu.addItem(toggle)
        let pause = menu.addItem(withTitle: "Pause bindings", action: #selector(pauseBindings), keyEquivalent: "")
        pause.target = self
        monitor.bindings.$active.map(\.isEmpty).removeDuplicates()
            .sink { pause.isHidden = $0 }.store(in: &subscriptions)
        let retry = menu.addItem(withTitle: "Retry unavailable keys", action: #selector(retryApproved), keyEquivalent: "")
        retry.target = self
        retry.toolTip = "Pause bindings and recheck this pad, saved approval and running apps. No presses are sent."
        retryItem = retry
        let forget = menu.addItem(withTitle: "Forget setup approval", action: #selector(forgetSetup), keyEquivalent: "")
        forget.target = self
        forget.toolTip = "Pause bindings, app linking and lighting. Review this Mac’s setup again to resume."
        monitor.recovery.$remembered.sink { forget.isHidden = !$0 }.store(in: &subscriptions)
        menu.addItem(withTitle: "Show Beckon…", action: #selector(show), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        addLaunchItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Beckon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        monitor.$session
            .combineLatest(monitor.$browsedPosition, monitor.$settingsBusy)
            .map { session, browsed, busy in
                (session.menuStatus(browsing: browsed != nil, reading: busy), session.link.buttonTitle)
            }
            .removeDuplicates(by: ==)
            .sink { [weak self] state, command in self?.updateServiceState(connection: state, command: command) }
            .store(in: &subscriptions)
        // Observe after the model finishes publishing the fields changed by one event.
        monitor.objectWillChange.merge(with: monitor.bindings.objectWillChange, monitor.recovery.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshMenuDetails(connection: serviceLabel.title) }
            .store(in: &subscriptions)
        refreshMenuDetails(connection: serviceLabel.title)
        refreshLaunchItems()
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === serviceMenu, let connection = menu.items.first?.title else { return }
        refreshMenuDetails(connection: connection)
        refreshLaunchItems()
    }

    private func addLaunchItems(to menu: NSMenu) {
        let start = menu.addItem(withTitle: "Start Listening at Launch", action: #selector(toggleStartAtLaunch),
                                 keyEquivalent: "")
        start.target = self
        start.toolTip = "Applies the next time Beckon launches."
        startAtLaunch = start
        let show = menu.addItem(withTitle: "Show Window at Launch", action: #selector(toggleShowAtLaunch),
                                keyEquivalent: "")
        show.target = self
        show.toolTip = "Turn off to open Beckon in the menu bar with its window closed."
        showAtLaunch = show

        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        login.target = self
        loginToggle = login
        let notice = NSMenuItem()
        notice.isEnabled = false
        menu.addItem(notice)
        loginNotice = notice
        let settings = menu.addItem(withTitle: "Open Login Items Settings…", action: #selector(openLoginSettings),
                                    keyEquivalent: "")
        settings.target = self
        loginSettings = settings
    }

    private func refreshLaunchItems() {
        startAtLaunch?.state = launchPreferences.isEnabled(.startListening) ? .on : .off
        showAtLaunch?.state = launchPreferences.isEnabled(.showWindow) ? .on : .off
        let state = loginItem.state
        switch state {
        case .enabled: loginToggle?.state = .on
        case .requiresApproval: loginToggle?.state = .mixed
        default: loginToggle?.state = .off
        }
        loginToggle?.isEnabled = state.canChange
        let notice = loginItem.guidance
        loginNotice?.title = notice ?? ""
        loginNotice?.isHidden = notice == nil
        loginSettings?.isHidden = !loginItem.showsSettings
    }

    private func refreshServiceState() {
        let session = monitor.session
        updateServiceState(connection: session.menuStatus(browsing: monitor.browsing, reading: monitor.settingsBusy),
                           command: session.link.buttonTitle)
        if let serviceLabel { refreshMenuDetails(connection: serviceLabel.title) }
    }

    private func updateServiceState(connection: String, command: String) {
        serviceLabel?.title = listening.willResume ? listening.notice ?? connection : connection
        if listening.suspended {
            serviceToggle?.title = listening.willResume ? "Stop listening" : "Start listening"
            serviceToggle?.isEnabled = listening.willResume && !quitting
        } else {
            serviceToggle?.title = command
            serviceToggle?.isEnabled = !quitting
        }
    }

    private func refreshMenuDetails(connection: String) {
        let state = PreviewStatus(monitor: monitor, bindings: monitor.bindings)
        let details = [state.actionWarning] + state.menuDetails
        for (item, detail) in zip(menuDetails, details) {
            item.title = detail ?? ""
            item.isHidden = detail == nil
        }
        retryItem?.isHidden = !monitor.canRetryApprovedBindings
        let held = monitor.bindings.heldKey != nil
        let recovery = monitor.recovery.checking ? "Checking approved bindings…" : monitor.recovery.notice
        let note = held ? "Shortcut held" : monitor.bindings.releaseNotice ?? recovery
        keyState?.title = note ?? ""
        keyState?.isHidden = note == nil
        let warning = note != nil || state.actionWarning != nil
        let symbol = held ? "waveform" : warning ? "exclamationmark.triangle" : "square.grid.3x3.fill"
        if symbol != lastSymbol, let button = status?.button {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Beckon")
            button.contentTintColor = held ? .systemRed : nil
            lastSymbol = symbol
        }
        let summary = ([connection, note] + details).compactMap { $0 }.joined(separator: " · ")
        status?.button?.toolTip = "Beckon · " + summary
        status?.button?.setAccessibilityLabel("Beckon · " + summary)
    }

    @objc private func toggleService() { listening.toggle() }

    @objc private func toggleStartAtLaunch() {
        launchPreferences.toggle(.startListening)
        refreshLaunchItems()
    }

    @objc private func toggleShowAtLaunch() {
        launchPreferences.toggle(.showWindow)
        refreshLaunchItems()
    }

    @objc private func toggleOpenAtLogin() {
        loginItem.toggle()
        refreshLaunchItems()
    }

    @objc private func openLoginSettings() {
        if loginItem.showsSettings { loginItem.openSettings() }
    }

    @objc private func retryApproved() { monitor.retryApprovedBindings() }

    @objc private func forgetSetup() { monitor.forgetAutomaticResume() }

    @objc private func pauseBindings() { monitor.pauseBindings() }

    @objc private func settings() {
        show()
        guard !monitor.editing, !monitor.recovery.reviewing else { return }
        if monitor.session.layout == nil { monitor.openSettings() }
        else { visibility.settingsRequest += 1 }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard windowCreated, let sender = notification.object as? NSWindow, sender === window else { return }
        visibility.visible = sender.occlusionState.contains(.visible)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard monitor.editing else { return true }
        guard !monitor.settingsBusy else { return false }
        guard visibility.hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved changes?"
        alert.informativeText = "Closing the editor keeps your last saved bindings."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        alert.beginSheetModal(for: sender) { [weak sender] response in
            if response == .alertSecondButtonReturn { sender?.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        visibility.visible = false
        if monitor.editing { monitor.setEditing(false) }
        monitor.endBindingReview()
        if monitor.testKey != nil { monitor.setBrowsing(true) }
        monitor.stopTesting()
    }

    @objc private func show() {
        if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        commandAccess.stop()
        listening.end()
        Task { @MainActor in
            await monitor.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        commandAccess.stop()
        listening.end()
        subscriptions.removeAll()
        monitor.stop()
    }
}
