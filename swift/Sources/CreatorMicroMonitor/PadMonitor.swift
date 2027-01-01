import Combine
import Foundation
import BeckonActions

/// The UI never keeps a device handle. Results from a previous run cannot change this one.
@MainActor
package final class PadMonitor: ObservableObject {
    @Published package private(set) var session = MonitorSession()
    @Published package private(set) var preferences = PadPreferences.initial
    @Published package private(set) var settingsError: String?
    @Published package private(set) var settingsBusy = false
    @Published package private(set) var editing = false
    var keyEdit: KeyEditScope?
    @Published package private(set) var testKey: PhysicalKey?
    @Published package private(set) var rehearsal = PressRehearsal()
    package let outcomes = SessionOutcomes()
    package let bindings: BindingService
    let integrations: LocalIntegrations
    package let recovery: ActionRecovery
    private let settings: SettingsState
    var files: PreferenceIO { settings.files }
    private let linking: AppLinking
    @Published package internal(set) var appFocusResult: LayerAppResult?
    var appFocusJob: Task<Void, Never>? { linking.activation }
    @Published package internal(set) var glowStatus: GlowStatus?
    @Published package private(set) var keyLightReport: KeyLightReport?
    private let lighting = LayerLighting()
    package let feedback = KeyFeedback()
    var glowJob: Task<Void, Never>? { lighting.job }
    var snapshot: PadPreferenceStore.Snapshot? { settings.snapshot }
    let listener: ListeningLifecycle
    @Published package private(set) var browsedPosition: LayerPosition?
    private(set) var openingSettings = false
    private(set) var connectionGeneration: UInt64 = 0
    @Published package private(set) var mappingConfirmed = false
    private let timer: ContactTimer
    private let useTimers: Bool

    package convenience init(providers: [any ActionProvider], integrations: [Integration],
                             discoverIntegrations: @escaping @MainActor () async -> [Integration] = { [] }) {
        self.init(useTimers: true, providers: providers, integrations: integrations,
                  integrationDefaults: .standard, discoverIntegrations: discoverIntegrations, appWorkspace: .system,
                  approvals: LocalApprovalStore(defaults: .standard)) { PadSource(emit: $0) }
        linking.observeWorkspace(on: self)
    }

    init(store: PadPreferenceStore = .init(), useTimers: Bool = false,
         timer: ContactTimer? = nil, holdTimer: ContactTimer? = nil,
         ownBundleID: String? = Bundle.main.bundleIdentifier,
         settingsWatchInterval: Duration = .seconds(2), providers: [any ActionProvider] = [],
         integrations: [Integration] = [], integrationDefaults: UserDefaults? = nil,
         discoverIntegrations: @escaping @MainActor () async -> [Integration] = { [] },
         appWorkspace: LayerAppWorkspace = .inactive, approvals: LocalApprovalStore? = nil,
         makeSource: @escaping (@escaping @Sendable (Message) -> Void) -> PadFeed) {
        self.settings = SettingsState(store: store, interval: settingsWatchInterval)
        self.recovery = ActionRecovery(store: approvals)
        let host = LocalIntegrations(native: providers, bundled: integrations, defaults: integrationDefaults,
                                     discover: discoverIntegrations)
        self.integrations = host
        self.bindings = BindingService(library: host.library(host.selection),
                                       holdTimer: holdTimer ?? ContactTimer(), outcomes: outcomes)
        self.linking = AppLinking(ownBundleID: ownBundleID, workspace: appWorkspace)
        self.useTimers = useTimers
        self.timer = timer ?? ContactTimer()
        self.listener = ListeningLifecycle(makeSource: makeSource)
        self.bindings.onSafetyRelease = { [weak self] in
            self?.recovery.setApproval(nil)
            self?.withdrawMapping()
        }
        self.bindings.onIndicatorsChanged = { [weak self] in
            guard let self else { return }
            self.feedback.update(on: self)
        }
        self.bindings.onActionCompleted = { [weak feedback] assignment in
            feedback?.refresh(after: assignment)
        }
    }

    package func startListening() {
        guard listener.canStart else { return }
        if !session.capAttributionSuspended { requestPreferencesRead(checking: snapshot) }
        start()
    }

    package func reloadLayout() {
        guard !editing, !openingSettings, !settingsBusy, session.link.running else { return }
        if case .changing = session.control { return }
        stop()
        requestPreferencesRead()
        start()
    }

    func start() {
        guard listener.canStart else { return }
        session.disconnect(.waiting)
        listener.start { [weak self] message in self?.receive(message) }
        startSettingsWatch()
    }

    func receive(_ message: Message) {
        defer {
            feedback.update(on: self)
            recovery.checkIfReady(on: self)
        }
        var layerChange: ConfirmedLayerChange?
        switch message {
        case .preferencesChanged(let revision):
            guard revision == settingsRevision else { return }
            invalidateSettings()
            return
        case .agentLight(let token, let position, let receipt, let status):
            guard token == session.connectionToken else { return }
            outcomes.record(receipt, status: status, at: position)
            return
        case .keyLighting(let token, let position, let report):
            guard token == session.connectionToken else { return }
            let completion = report.status == .accepted || report.status == .unconfirmed
            if position == session.active, !completion || keyLightReport?.status == .sent {
                keyLightReport = report
                outcomes.record(report, at: position)
            } else {
                outcomes.finishPending(report, at: position)
            }
            return
        case .keyLightingHistory(let token, let position, let report):
            guard token == session.connectionToken else { return }
            outcomes.finishPending(report, at: position)
            return
        case .glow(let token, let position, let status):
            if token == session.connectionToken, position == session.active { glowStatus = status }
            return
        case .power(let token, let power):
            if token == session.connectionToken { session.power = power }
            return
        case .link(let link):
            keyEdit = nil
            recovery.cancel()
            bindings.pause()
            mappingConfirmed = false
            if !link.running {
                settings.stopWatching()
                listener.stop()
            }
            session.disconnect(link)
        case .connected(let token, let transport, let cache):
            keyEdit = nil
            recovery.request()
            bindings.pause()
            outcomes.newConnection()
            connectionGeneration += 1
            mappingConfirmed = false
            var next = session
            next.attach(token, transport: transport, cache: cache)
            if !next.capAttributionSuspended { next.configureCaps(preferences) }
            session = next
        case .activity(let token, let event, let time, let state, let held, let source):
            guard session.connectionToken == token else { return }
            let previous = session
            var next = previous
            let contact = next.observe(event, control: state, keyHeld: held, connection: token, at: time)
            if state == .layoutChanged || previous.active?.profile != next.active?.profile {
                connectionGeneration += 1
                mappingConfirmed = false
            }
            if let active = next.active, previous.active != active {
                feedback.layerChanged()
            }
            session = next
            if held {
                linking.cancelSelection()
                linking.cancelActivation()
                lighting.cancel()
            }
            if previous.active == next.active && previous.control == state {
                if let contact {
                    rehearse(contact, at: time)
                    if state == .ready, bindings.enabled {
                        bindings.receive(contact, at: time) { [weak self] held in
                            guard let self, let mapping = self.mappingForAction(holding: held) else { return false }
                            return await self.permitsLiveAction(mapping, holding: held)
                        }
                    }
                }
                return
            }
            // Capture eligibility before a layer change can end a gesture test.
            if let source, layerActionsReady, !previous.keyHeld, let review = mappingReview,
               let old = previous.active, old != review.position, old.profile == review.position.profile {
                layerChange = ConfirmedLayerChange(source: source, review: review)
            }
            if next.active == nil || previous.active?.profile != next.active?.profile {
                bindings.pause()
            } else {
                switch state {
                case .ready, .changing: bindings.interrupt()
                default: bindings.pause()
                }
            }
        }
        stopTesting()
        endLayerActions()
        updateFocusObservation()
        if glowStatus != nil { glowStatus = nil }
        if keyLightReport != nil { keyLightReport = nil }
        if let layerChange {
            lighting.schedule(layerChange, on: self)
            linking.layerChanged(layerChange, on: self)
        }
    }

    package func stop() {
        pauseInteractions()
        settings.stopWatching()
        linking.setObservation(false)
        listener.stop()
        mappingConfirmed = false
        glowStatus = nil
        keyLightReport = nil
        session.disconnect(.stopped)
    }

    package func shutdown() async {
        stop()
        await listener.shutdown()
    }

    package func resetCounts() {
        // Clearing raw contacts mid-hold would hide the matching key-up.
        guard !session.keyHeld, bindings.heldKey == nil else { return }
        stopTesting()
        rehearsal.reset()
        session.resetCounts()
        outcomes.clear()
        keyLightReport = nil
    }

    // MARK: User-owned settings

    package var settingsURL: URL { files.store.url }
    package var settingsRevision: UInt64? { settings.availableRevision(in: session) }

    /// A settings request can race the launch read. Present the editor only
    /// when that exact read has finished, including the error/reload state.
    package func openSettings() {
        guard !editing, !openingSettings, !recovery.reviewing else { return }
        openingSettings = true
        pauseInteractions()
        if settingsBusy { return }
        if settingsLoaded || session.capAttributionSuspended { finishOpeningSettings() }
        else { requestPreferencesRead() }
    }

    private func finishOpeningSettings() {
        guard openingSettings else { return }
        openingSettings = false
        setEditing(true)
    }

    package var settingsManaged: Bool { snapshot?.isReadOnly == true }
    package var settingsExist: Bool { snapshot?.exists == true }
    package var settingsLoaded: Bool { snapshot != nil }
    package var needsReview: Bool { preferences.needsReview(for: session.layout) }

    // Reserve the read before the listener can deliver its first callback,
    // even when the user asks to open Settings in the same run loop turn.
    private func requestPreferencesRead(checking previous: PadPreferenceStore.Snapshot? = nil) {
        guard !settingsBusy else { return }
        beginSettingsAccess()
        session.suspendCapAttribution()
        Task { await readPreferences(checking: previous) }
    }

    package func loadPreferences() async {
        guard !settingsBusy else { return }
        beginSettingsAccess()
        await readPreferences()
    }

    private func beginSettingsAccess() {
        integrations.lookup = nil
        settingsBusy = true
        settings.stopWatching()
        pauseInteractions()
    }

    private func finishSettingsAccess() {
        settingsBusy = false
        finishOpeningSettings()
        updateFocusObservation()
        startSettingsWatch()
        recovery.checkIfReady(on: self)
    }

    private func readPreferences(checking previous: PadPreferenceStore.Snapshot? = nil) async {
        defer { finishSettingsAccess() }
        if integrations.hasAdditionalSelection {
            await refreshIntegrations()
        }
        do {
            switch try await settings.read(checking: previous) {
            case .unchanged:
                session.configureCaps(preferences)
            case .loaded(let changed):
                if changed { mappingConfirmed = false }
                publishPreferences()
            }
        } catch {
            switch error {
            case .changedOnDisk: invalidateSettings()
            case .unavailable(let message): invalidateSettings(message: message)
            }
        }
    }

    package func settingsSaveDecision(_ draft: PadPreferences, revision: UInt64?,
                                      confirming review: MappingReview? = nil) -> SettingsSaveDecision {
        settings.saveDecision(draft, revision: revision, confirming: review, in: session,
                              currentReview: editing ? mappingReview : nil, busy: settingsBusy,
                              hasError: settingsError != nil)
    }

    @discardableResult
    package func savePreferences(_ draft: PadPreferences, revision: UInt64?,
                                 confirming review: MappingReview? = nil) async -> Bool {
        let decision = settingsSaveDecision(draft, revision: revision, confirming: review)
        switch decision.outcome {
        case .blocked:
            if decision.pausesLayerActions {
                endLayerActions()
                settingsError = "The saved layout changed. Reload and review the layer settings."
                updateFocusObservation()
            }
            return false
        case .confirmConnection:
            guard let snapshot, let review else { return false }
            // A connection-only confirmation also works with managed dotfiles.
            beginSettingsAccess()
            let current = await files.matches(snapshot)
            if !current { invalidateSettings() }
            finishSettingsAccess()
            guard current, editing, settingsError == nil else { return false }
            return confirmMapping(review)
        case .write:
            guard let snapshot, let revision else { return false }
            return await writePreferences(draft, replacing: snapshot, revision: revision, confirming: review)
        }
    }

    private func writePreferences(_ draft: PadPreferences, replacing snapshot: PadPreferenceStore.Snapshot,
                                  revision: UInt64, confirming review: MappingReview?) async -> Bool {
        beginSettingsAccess()
        defer { finishSettingsAccess() }
        do {
            try await settings.save(draft, replacing: snapshot)
            if recovery.remembered { recovery.setApproval(nil) }
            if draft.linkOverrides != preferences.linkOverrides { withdrawMapping() }
            publishPreferences()
            // The write can outlast a disconnect. Never carry a review to a
            // new connection or to a position that changed during the save.
            if let review, editing, review == currentMapping(at: revision) {
                mappingConfirmed = true
            }
            return true
        } catch {
            switch error {
            case .changedOnDisk: invalidateSettings()
            case .unavailable(let message): settingsError = message
            }
            return false
        }
    }

    private func publishPreferences() {
        settingsError = nil
        preferences = settings.preferences
        session.configureCaps(preferences)
    }

    private func startSettingsWatch() {
        guard session.link.running, !settingsBusy, settingsRevision != nil else { return }
        settings.startWatching { [weak self] revision in
            guard let self, self.settingsRevision == revision else { return }
            self.invalidateSettings()
        }
    }

    // MARK: Layer control

    package func setEditing(_ enabled: Bool) {
        if !enabled {
            integrations.lookup = nil
            openingSettings = false
            keyEdit = nil
        }
        guard editing != enabled else { return }
        editing = enabled
        pauseInteractions()
        resumeIfApproved()
    }

    package var browsing: Bool { browsedPosition != nil }
    package var displayedPosition: LayerPosition {
        if let browsedPosition {
            return session.layout?[browsedPosition] == nil
                ? LayerPosition(profile: 0, layer: 1) : browsedPosition
        }
        return session.active ?? LayerPosition(profile: 0, layer: 0)
    }

    package func browse(_ position: LayerPosition) {
        guard session.layout?[position] != nil else { return }
        setBrowsePosition(position)
    }

    package func setBrowsing(_ enabled: Bool) {
        guard browsing != enabled else { return }
        setBrowsePosition(enabled ? session.active ?? LayerPosition(profile: 0, layer: 1) : nil)
    }

    private func setBrowsePosition(_ position: LayerPosition?) {
        browsedPosition = position
        pauseInteractions()
        resumeIfApproved()
    }

    @discardableResult
    func confirmMapping(_ review: MappingReview) -> Bool {
        guard mappingReview == review else { return false }
        mappingConfirmed = true
        updateFocusObservation()
        feedback.update(on: self)
        return true
    }

    private func updateFocusObservation() {
        linking.setObservation(mappingConfirmed && preferences.hasAppLinks)
    }

    /// Editing, Browse and settings I/O suspend every live gesture. A
    /// confirmed switch between layers can keep the reviewed actions armed.
    private func pauseInteractions() {
        recovery.cancel()
        bindings.pause()
        endLayerActions()
        stopTesting()
    }

    func resumeIfApproved() {
        guard acceptsLiveActions, recovery.remembered else { return }
        recovery.request()
        recovery.checkIfReady(on: self)
    }

    func withdrawMapping() {
        mappingConfirmed = false
        endLayerActions()
        updateFocusObservation()
    }

    private func endLayerActions() {
        linking.cancelSelection()
        linking.cancelActivation()
        lighting.cancel()
        feedback.stop(on: self)
        if appFocusResult != nil { appFocusResult = nil }
    }

    @discardableResult
    func focused(_ app: FocusIdentity) -> Task<Void, Never>? {
        linking.focused(app, on: self)
    }

    func invalidateSettings(message: String = "Preferences changed outside Beckon. Reload the layout to continue.") {
        pauseInteractions()
        settings.stopWatching()
        mappingConfirmed = false
        session.suspendCapAttribution()
        settingsError = message
        updateFocusObservation()
    }

    package func selectLayer(_ position: LayerPosition) {
        select(position, with: LayerIntent())
    }

    package func stepLayer(_ position: LayerPosition) {
        select(position, with: LayerIntent(stepping: true))
    }

    func select(_ position: LayerPosition, with requested: LayerIntent) {
        guard session.canSelectLayer, acceptsLiveActions,
              let from = session.active, from != position, from.profile == position.profile,
              KeypadGeometry.liveLayers.contains(position.layer), session.layout?[position] != nil,
              let token = session.connectionToken else { return }
        bindings.interrupt()
        linking.beginSelection(requested)
        linking.cancelActivation()
        lighting.cancel()
        listener.source?.select(LayerSelection(position: position, from: from, connection: token, intent: requested))
    }

    // MARK: Local gesture rehearsal

    package func test(_ key: PhysicalKey) {
        guard canTest(key) else { return }
        pauseInteractions()
        rehearsal = preferences.binding(for: key) == nil ? PressRehearsal() :
            PressRehearsal(holdMilliseconds: BindingService.tapLimit)
        testKey = session.canonical(key)
    }

    package func stopTesting() {
        guard testKey != nil else { return }
        timer.cancel()
        rehearsal.cancel()
        testKey = nil
    }

    private func rehearse(_ transition: ContactTransition, at ms: Int) {
        guard let testKey else { return }
        switch transition {
        case .overlap: rehearsal.cancel()
        case .down(testKey): rehearsal.down(at: ms)
        case .up(testKey): rehearsal.up(at: ms)
        default: return
        }
        timer.cancel()
        guard useTimers, let deadline = rehearsal.deadline else { return }
        timer.schedule(at: deadline) { [weak self] in
            self?.rehearsal.advance(to: deadline)
        }
    }
}
