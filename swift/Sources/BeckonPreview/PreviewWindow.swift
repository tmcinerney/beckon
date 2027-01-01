import SwiftUI
import CreatorMicroMonitor
import IOKit.hidsystem

@MainActor
struct PreviewWindow: View {
    @ObservedObject var monitor: PadMonitor
    @ObservedObject private var bindings: BindingService
    @ObservedObject private var feedback: KeyFeedback
    @ObservedObject private var recovery: ActionRecovery
    private var session: MonitorSession { monitor.session }

    @ObservedObject private var listening: PreviewListeningLifecycle
    @ObservedObject private var visibility: PreviewVisibility
    private let appearancePreferences: AppearancePreferences
    @State private var appearance: PadAppearance
    @State private var selection = Control.key(1)
    @State private var viewedLayer: LayerPosition?
    @State private var cached: Result<InputLayout, InputLayout.Problem>?
    typealias OfflineReader = @Sendable () async -> Result<InputLayout, InputLayout.Problem>
    private let readOffline: OfflineReader?
    private let commandAccess: CommandAccess?
    @State private var trial = LightingTrial()
    @State private var section: InspectorSection = .key
    @State private var selectedSector = 0
    @State private var reviewAfterSettings = false
    @State private var lightingPaused = false
    @State private var inlineEdit: InlineEdit?
    @State private var settingsPage: PadSettings.Page = .layout

    private struct InlineEdit {
        let position: LayerPosition
        let page: PadSettings.Page
        var key: Int?
    }

    init(monitor: PadMonitor, selection: Control = .key(1), visibility: PreviewVisibility = PreviewVisibility(),
         listening: PreviewListeningLifecycle? = nil, readOffline: OfflineReader? = nil,
         commandAccess: CommandAccess? = nil, appearanceDefaults: UserDefaults = .standard) {
        appearancePreferences = AppearancePreferences(defaults: appearanceDefaults)
        _appearance = State(initialValue: appearancePreferences.value)
        self.commandAccess = commandAccess
        self.readOffline = readOffline
        self.listening = listening ?? PreviewListeningLifecycle(monitor: monitor)
        self.visibility = visibility
        self.monitor = monitor
        self.bindings = monitor.bindings
        self.feedback = monitor.feedback
        self.recovery = monitor.recovery
        _selection = State(initialValue: selection)
    }

    private var device: DevicePresentation {
        DevicePresentation(session: session, cached: cached, viewed: inlineEdit?.position ?? viewedLayer, reported: monitor.displayedPosition)
    }
    private var position: LayerPosition { device.position }
    private var layer: PadLayer? { device.layout?[position] }
    private var bindingRestriction: String? { layer == nil ? nil : position.bindingRestriction }
    private var switching: Bool {
        if case .changing = session.control { return true }
        return false
    }
    private var showingHardware: Bool {
        !monitor.browsing && session.active == position && session.link == .connected
    }
    private var activeLayerLabel: String {
        guard let active = session.active else { return "On pad   Unknown" }
        if !session.needsLayoutCheck, let name = session.layout?[active]?.name {
            return "On pad   \(active.layer) · \(name)"
        }
        return "On pad   Layer \(active.layer)"
    }
    private var canPreviewLighting: Bool {
        session.link == .connected && layer != nil && !session.needsLayoutCheck && !monitor.editing
    }
    private var agentLightsEnabled: Bool {
        guard monitor.layerActionsReady, let transport = session.transport else { return false }
        return monitor.preferences.keyLighting(for: transport) == .agents
    }

    @ViewBuilder private func agentLightingHint(for key: PhysicalKey) -> some View {
        if !agentLightsEnabled, let transport = session.transport,
           let status = feedback.indicators[key], case .agent = status, status.color != nil {
            HStack {
                Text("Status on screen only").foregroundStyle(.secondary)
                Spacer()
                Button("Pad lights…") { openSettings(page: .lights) }
                    .buttonStyle(.link)
                    .accessibilityLabel("Set up agent lights on \(transport.rawValue)")
                    .help("Choose + Agents for \(transport.rawValue) to show status on the pad. Opening settings pauses bindings.")
                    .disabled(monitor.settingsBusy || switching || session.keyHeld)
            }.font(.callout)
        }
    }

    private var inspectionSelection: Binding<Control> {
        Binding(get: { selection }, set: { control in
            selection = control
            section = .key
        })
    }

    private var pad: some View {
        let controls = ControlLayoutPresentation(layer: layer, caps: monitor.preferences.caps,
                                                 trackingPaused: session.needsLayoutCheck)
        let inspection = ControlInspection(session: session, position: position, presentation: controls[selection],
                                           displayedLayer: layer, readOnly: device.readOnly)
        return VStack(spacing: 0) {
            LayerBar(navigation: LayerNavigation(layout: device.layout, position: position,
                                                 active: session.active, browsing: true),
                     checking: session.control == .reading,
                     canChangeMode: !switching, canSelectLayer: session.canSelectLayer,
                     testing: monitor.testKey != nil,
                     chooseLayer: inspect, stepLayer: inspect, chooseProfile: inspect)
                .disabled(monitor.editing)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    KeypadView(session: session, position: position, selection: inspectionSelection,
                               controls: controls,
                               showPhysicalFeedback: showingHardware && !session.needsLayoutCheck,
                               lightsVisible: visibility.visible && canPreviewLighting, lightsPaused: lightingPaused,
                               trial: section == .layer ? trial : LightingTrial(),
                               indicators: feedback.indicators, preferences: monitor.preferences,
                               showAgentLights: agentLightsEnabled && trial.choice == .saved)
                        .opacity(session.needsLayoutCheck ? 0.68 : 1)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 28)
                    HStack(spacing: 5) {
                        if switching || session.control == .reading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.3.layers.3d")
                        }
                        Text(device.readOnly ? (session.link == .connected ? "Saved layout · Read-only" : "Offline · Read-only") : activeLayerLabel)
                            .lineLimit(1)
                        Spacer(minLength: 5)
                        switchButton
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 22).padding(.bottom, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(monitor.editing)
                Divider()
                inspector(inspection)
            }
            Divider()
            PadWindowFooter(monitor: monitor, bindings: bindings, recovery: recovery, device: device,
                            showingHardware: showingHardware, switching: switching,
                            showAccess: showAccess, configure: { openSettings(page: $0) })
        }
    }

    private func inspector(_ inspection: ControlInspection) -> some View {
        let editor = monitor.editing ? inlineEdit.map { edit in
            PadSettings(monitor: monitor, position: edit.position, key: edit.key, page: edit.page,
                        requestReview: { reviewAfterSettings = true },
                        dirtyChanged: { visibility.hasUnsavedChanges = $0 })
        } : nil
        return PadInspector(monitor: monitor, commandAccess: commandAccess, device: device, appearance: $appearance,
                            section: $section, trial: $trial, paused: $lightingPaused,
                            canEdit: !device.readOnly && !monitor.settingsBusy && !switching && !session.keyHeld,
                            configure: { openSettings(page: $0) }, editor: editor) {
            ControlInspector(inspection: inspection, selectedSector: $selectedSector, testing: monitor.testKey != nil,
                             showsPhysicalFeedback: showingHardware,
                             canTest: inspection.key.map(monitor.canTest) == true,
                             startTest: monitor.test) {
                keyAssignment(inspection)
            }
            if inspection.presentation.id == .sensor, !device.readOnly {
                layerSensorAction
            }
            if monitor.testKey == nil, let cap = CapPosition(inspection.presentation) {
                Divider()
                KeycapFinishControl(appearance: $appearance, position: cap)
            }
            if monitor.testKey != nil {
                Divider()
                GesturePanel(rehearsal: monitor.rehearsal, done: monitor.stopTesting)
            }
        }
    }

    @ViewBuilder private var layerSensorAction: some View {
        if showingHardware, let next = LayerNavigation(layout: device.layout, position: position,
                                                        active: session.active, browsing: false).cycleTarget,
           let layer = device.layout?[next] {
            Divider()
            let name = layer.name.isEmpty ? "Layer \(next.layer)" : layer.name
            Button { monitor.stepLayer(next) } label: {
                Label("Cycle pad to \(name)", systemImage: "arrow.right.circle")
            }
            .disabled(!session.canSelectLayer || monitor.settingsBusy || switching || monitor.testKey != nil)
            if monitor.preferences.focusLinkedApplications && monitor.layerActionsReady {
                Text("The linked app may come forward after the focus delay.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else if !showingHardware, session.active != nil {
            Text("View the layer marked On pad to cycle from it.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            if recovery.reviewing {
                ReviewBindings(monitor: monitor, close: monitor.endBindingReview)
            } else if monitor.editing && inlineEdit == nil {
                PadSettings(monitor: monitor, position: position, key: selection.key(on: position)?.number, page: settingsPage,
                            requestReview: { reviewAfterSettings = true },
                            dirtyChanged: { visibility.hasUnsavedChanges = $0 })
            } else {
                VStack(spacing: 0) {
                    PadWindowHeader(monitor: monitor, listening: listening, switching: switching)
                    Divider()
                    if inlineEdit == nil, device.layout == nil, let issue = device.issue {
                        DevicePlaceholder(issue: issue, showAccess: accessAction)
                        // Without a layout there is no Device tab. Keep revocation reachable.
                        if let commandAccess, commandAccess.enabled || commandAccess.error != nil {
                            CommandAccessSettings(access: commandAccess, showTools: false)
                                .frame(maxWidth: 480).padding(.bottom, 24)
                        }
                    } else {
                        pad
                    }
                }
            }
        }
    }

    var body: some View {
        content.environment(\.padAppearance, appearance).task(id: session.link) {
            guard session.link != .connected, session.link != .multiple,
                  session.layout == nil, let readOffline else {
                cached = nil
                return
            }
            let saved = await readOffline()
            if !Task.isCancelled { cached = saved }
        }
        .frame(minWidth: 778, maxWidth: .infinity, minHeight: 576, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: appearance) { appearancePreferences.value = $0 }
        .onChange(of: monitor.editing) { editing in
            guard !editing else { return }
            visibility.hasUnsavedChanges = false
            inlineEdit = nil
            settingsPage = .layout
            if reviewAfterSettings {
                reviewAfterSettings = false
                if monitor.canReviewBindings { monitor.beginBindingReview() }
            }
        }
        .onAppear { feedback.setVisible(visibility.visible, on: monitor) }
        .onChange(of: visibility.visible) { feedback.setVisible($0, on: monitor) }
        .onChange(of: visibility.settingsRequest) { _ in
            if inlineEdit == nil { section = .device }
        }
        .onDisappear { feedback.setVisible(false, on: monitor) }
        .onChange(of: position) { _ in selectedSector = 0 }
        .onChange(of: session.active) { active in
            if active == viewedLayer { viewedLayer = nil }
        }
        .onChange(of: session.link) { link in
            if link == .connected { viewedLayer = nil }
        }
        .onChange(of: selection) { control in
            selectedSector = 0
            if let key = monitor.testKey, control.key(on: position).map(session.canonical) != key {
                monitor.stopTesting()
            }
        }
        .onChange(of: session.pressSequence) { _ in
            guard showingHardware, monitor.testKey == nil, !monitor.editing, !recovery.reviewing, let last = session.lastKey else { return }
            selection = .key(last.number)
        }
    }

    @ViewBuilder private func keyAssignment(_ inspection: ControlInspection) -> some View {
        if let key = inspection.key, bindingRestriction == nil,
           inspection.presentation.eligibility == .eligible, monitor.testKey == nil {
            let canonical = inspection.presentation.pair.map { PhysicalKey(position: key.position, number: $0.first) } ?? key
            let saved = monitor.preferences.binding(for: canonical)
            if device.readOnly {
                Text(saved.map { bindings.title(for: $0.target) } ?? "Unassigned").font(.headline)
            } else {
                KeyBindingRow(key: canonical, targetTitle: saved.map { bindings.title(for: $0.target) },
                          descriptor: saved.flatMap { bindings.descriptor(for: $0.target) },
                          pin: saved, indicator: feedback.indicators[canonical],
                          missingStatus: feedback.missingStatus.contains(canonical),
                          enabled: bindings.active.contains { $0.id == canonical }) {
                inlineEdit = InlineEdit(position: canonical.position, page: .bindings, key: canonical.number)
                monitor.openKeyEditor(canonical)
                if !monitor.editing { inlineEdit = nil }
            }.disabled(monitor.settingsBusy || switching || session.keyHeld)
                agentLightingHint(for: canonical)
            }
        }
    }

    /// Window navigation never suspends the service or sends a hardware request.
    private func inspect(_ layer: LayerPosition) {
        guard device.layout?[layer] != nil else { return }
        viewedLayer = layer == session.active ? nil : layer
    }

    @ViewBuilder private var switchButton: some View {
        if monitor.browsing {
            Button("Return to pad") {
                viewedLayer = nil
                monitor.setBrowsing(false)
            }
        } else if !device.readOnly, let active = session.active, active != position, let layer,
                  active.profile == position.profile, position.bindingRestriction == nil {
            Button("Switch pad to \(layer.name)") { monitor.selectLayer(position) }
                .lineLimit(1).truncationMode(.tail)
                .disabled(!session.canSelectLayer || monitor.testKey != nil || monitor.settingsBusy)
                .help(monitor.preferences.focusLinkedApplications
                      ? "Switch the physical layer. A linked running app may come forward."
                      : "Switch the physical pad to this layer.")
        } else if !device.readOnly, let active = session.active, active != position {
            Button("Show active layer") { inspect(active) }
        }
    }

    private func openSettings(page: PadSettings.Page) {
        guard !monitor.editing, inlineEdit == nil else { return }
        if page.isInline {
            inlineEdit = InlineEdit(position: position, page: page)
        } else {
            settingsPage = page
        }
        monitor.openSettings()
    }

    private var accessAction: (() -> Void)? {
        guard session.link == .needsAccess else { return nil }
        return { showAccess() }
    }

    private func showAccess() {
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeUnknown {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        } else if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        }
    }
}
