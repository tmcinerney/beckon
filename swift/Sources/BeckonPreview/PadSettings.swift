import SwiftUI
import CreatorMicroMonitor

extension KeyPair {
    var title: String { "\(first) + \(second)" }
    var label: String { KeyBinding.keyLabel(for: numbers) }
}

@MainActor
struct PadSettings: View {
    enum Page: String {
        case bindings = "Key assignment", appLink = "Linked app", layerTools = "Layer tools"
        case layout = "Keycaps", apps = "App switching", lights = "Lighting", integrations = "Integrations"

        var isInline: Bool { self == .bindings || self == .appLink || self == .layerTools }
        static let devicePages: [Self] = [.layout, .apps, .lights, .integrations]
    }

    @ObservedObject var monitor: PadMonitor
    let position: LayerPosition
    var key: Int?
    var page: Page = .layout
    var requestReview: (() -> Void)?
    var dirtyChanged: ((Bool) -> Void)?
    @State private var draft: SettingsDraft?

    var body: some View {
        Group {
            if let draft = Binding($draft) {
                SettingsEditor(monitor: monitor, draft: draft, position: position, key: key, page: page,
                               requestReview: requestReview)
            } else {
                VStack(spacing: 12) {
                    if monitor.settingsBusy {
                        ProgressView("Reading preferences…")
                    } else {
                        Text(monitor.settingsError ?? "Preferences are loading.")
                        if monitor.settingsError != nil {
                            Button("Reload") { Task { await monitor.loadPreferences() } }
                        }
                    }
                    Button("Cancel") { monitor.setEditing(false) }.keyboardShortcut(.cancelAction)
                }
                .padding(22)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .interactiveDismissDisabled(monitor.settingsBusy)
            }
        }
        .frame(minWidth: page.isInline ? nil : 640, idealWidth: page.isInline ? nil : 716,
               minHeight: page.isInline ? nil : 440, idealHeight: page.isInline ? nil : 510)
        .background(Color(nsColor: page.isInline ? .controlBackgroundColor : .windowBackgroundColor))
        .onAppear(perform: beginDraft)
        .onChange(of: draft?.isDirty == true) { dirtyChanged?($0) }
        .onChange(of: monitor.settingsRevision) { _ in beginDraft() }
    }

    private func beginDraft() {
        guard draft == nil, let revision = monitor.settingsRevision else { return }
        draft = SettingsDraft(monitor.preferences, revision: revision, integrations: monitor.integrationSettings)
    }
}

@MainActor
struct SettingsEditor: View {
    @ObservedObject var monitor: PadMonitor
    @Binding private var draft: SettingsDraft
    @State private var preview: KeyLayoutSettings.Preview
    @State private var page: PadSettings.Page
    @State private var saveError: String?
    @State private var saving = false
    private let requestReview: (() -> Void)?

    init(monitor: PadMonitor, draft: Binding<SettingsDraft>, position: LayerPosition, key: Int?,
         page: PadSettings.Page, requestReview: (() -> Void)? = nil) {
        self.requestReview = requestReview
        self.monitor = monitor
        _draft = draft
        let selected = key ?? draft.wrappedValue.value.caps.first?.first ?? 11
        let first = LayerPosition(profile: 0, layer: 1)
        let displayed = page.isInline || monitor.session.layout?[position] != nil ? position : first
        _preview = State(initialValue: KeyLayoutSettings.Preview(selected: selected, position: displayed))
        _page = State(initialValue: page)
    }

    private var draftIsCurrent: Bool { monitor.settingsRevision == draft.revision }
    private var blocksFollowing: Bool { monitor.session.layout == nil || monitor.session.control == .layoutChanged }
    private var canEditPreferences: Bool { draftIsCurrent && !monitor.settingsManaged }

    var body: some View {
        VStack(spacing: 0) {
            if !page.isInline {
                header
                Divider()
            }
            currentPage
                .frame(maxWidth: page.isInline ? .infinity : 800, maxHeight: .infinity, alignment: .topLeading)
                .padding(page.isInline ? 18 : 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(monitor.settingsBusy)
            Divider()
            if page.isInline { inlineFooter } else { footer }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving || monitor.settingsBusy || draft.isDirty)
        .onChange(of: draft.integrations) { _ in saveError = nil }
    }

    private var header: some View {
        HStack {
            Label("Device settings", systemImage: "slider.horizontal.3")
                .font(.title3.weight(.semibold))
            Spacer()
            Picker("Settings", selection: $page) {
                ForEach(PadSettings.Page.devicePages, id: \.self) { item in Text(item.rawValue).tag(item) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        .frame(maxWidth: 800).padding(.horizontal, 20).frame(height: 56)
    }

    @ViewBuilder private var currentPage: some View {
        let revert = RevertSettingsChanges(enabled: draft.isDirty, action: revertDraft)
        switch page {
        case .layout:
            KeyLayoutSettings(session: monitor.session, preferences: $draft.value, preview: $preview,
                              draftIsCurrent: draftIsCurrent, settingsManaged: monitor.settingsManaged, revert: revert)
        case .bindings:
            BindingSettings(layout: monitor.session.layout, bindings: monitor.bindings.picker,
                            preferences: $draft.value, position: preview.position, number: preview.selected,
                            editable: canEditPreferences && !blocksFollowing)
        case .appLink, .layerTools:
            let layerEditor = VStack(alignment: .leading, spacing: 14) {
                if let layer = monitor.session.layout?[preview.position] {
                    LayerHeading(layer: layer, position: preview.position)
                }
                if page == .appLink {
                    LayerAppLinkEditor(monitor: monitor, position: preview.position, preferences: $draft.value,
                                       editable: canEditPreferences && !blocksFollowing, reviewsOnSave: reviewOnSave != nil)
                } else if let layout = monitor.session.layout {
                    LayerBindingTools(layout: layout, position: preview.position, preferences: $draft.value,
                                      bindings: monitor.bindings.picker, editable: canEditPreferences && !blocksFollowing)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            ScrollView { layerEditor }
                .accessibilityRepresentation { layerEditor }
        case .integrations:
            IntegrationSettingsView(registry: monitor.registry(for: draft.integrations), selection: $draft.integrations,
                                    bindings: draft.value.bindings, revert: revert, refresh: monitor.refreshIntegrations)
                .disabled(!draftIsCurrent)
        case .lights:
            PadGlowSettings(monitor: monitor, preferences: $draft.value, pendingReview: $draft.review,
                            editable: canEditPreferences, reviewOrder: { page = .apps },
                            revert: revert, reviewsOnSave: reviewOnSave != nil)
        case .apps:
            AppLinkingSettings(monitor: monitor, preferences: $draft.value, pendingReview: $draft.review,
                                 canEditPreferences: canEditPreferences, revert: revert)
        }
    }

    private var directEdit: PhysicalKey? {
        guard page == .bindings, draft.review == nil else { return nil }
        let key = PhysicalKey(position: preview.position, number: preview.selected)
        return monitor.canApplyKeyEdit(draft.value, key: key, revision: draft.revision) ? key : nil
    }

    // Imports and broader setup changes are reviewed together. An individual
    // edit can use Save when the rest of the setup is still verified.
    private var reviewOnSave: (() -> Void)? {
        guard directEdit == nil, draft.changedPreferences || draft.changedIntegrations, !monitor.browsing,
              let profile = monitor.mappingReview?.position.profile, profile == preview.position.profile,
              draft.value.bindings.contains(where: { $0.id.position.profile == profile }) else { return nil }
        return requestReview
    }

    private var inlineFooter: some View {
        let outcome = draft.saveDecision(monitor)
        let problem = draft.integrationProblem(monitor)
        let issue = saveError ?? problem ?? warning(for: outcome)
        return VStack(alignment: .leading, spacing: 8) {
            if let issue {
                Text(issue).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let key = directEdit, let pin = draft.value.binding(for: key) {
                if draft.original.binding(for: key)?.target != pin.target,
                   let action = monitor.bindings.descriptor(for: pin.target) {
                    Text(action.disclosure).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Save applies this key now, after restart and when this pad reconnects.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if draft.isDirty {
                    Button("Revert", action: revertDraft).buttonStyle(.link)
                } else if !draftIsCurrent {
                    reloadButton
                }
                Spacer()
                draftButtons(blocked: outcome.isBlocked || problem != nil)
            }
        }
        .disabled(monitor.settingsBusy)
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var footer: some View {
        let outcome = draft.saveDecision(monitor)
        let problem = draft.integrationProblem(monitor)
        let warning = saveError ?? problem ?? warning(for: outcome)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let warning {
                    Text(warning).foregroundStyle(.secondary)
                        .lineLimit(2).help(warning).accessibilityLabel(warning)
                } else if page == .integrations {
                    Text("Integration choices stay on this Mac.").foregroundStyle(.secondary)
                } else {
                    Text("Preferences are saved on this Mac.").foregroundStyle(.secondary)
                }
                if page != .integrations || draft.changedPreferences {
                    Text(displayPath)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help(monitor.settingsURL.path)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            SettingsBackupMenu(current: monitor.preferences, draft: $draft.value,
                               layout: blocksFollowing ? nil : monitor.session.layout,
                               canEdit: draftIsCurrent && !monitor.settingsManaged && !monitor.settingsBusy,
                               settingsURL: monitor.settingsURL, didRestore: { draft.review = nil })
                .fixedSize()
            reloadButton
            draftButtons(blocked: outcome.isBlocked || problem != nil)
        }
        .disabled(monitor.settingsBusy)
        .frame(maxWidth: 800).padding(.horizontal, 20).frame(height: 74).font(.callout)
    }

    private var reloadButton: some View {
        Button("Reload") { Task { await reloadDraft() } }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(draft.isDirty)
            .help(draft.isDirty ? "Revert changes before reloading." : "Reload this Mac’s preferences.")
    }

    @ViewBuilder private func draftButtons(blocked: Bool) -> some View {
        let review = reviewOnSave
        Button("Cancel") { monitor.setEditing(false) }.keyboardShortcut(.cancelAction)
        Button(review == nil ? "Save" : "Save & Review…") { Task { await saveDraft(then: review) } }
            .fixedSize()
            .keyboardShortcut(.defaultAction)
            .disabled(blocked)
    }

    private func reloadDraft() async {
        guard !draft.isDirty, !monitor.settingsBusy else { return }
        saveError = nil
        await monitor.loadPreferences()
        if let revision = monitor.settingsRevision, monitor.settingsError == nil {
            draft = SettingsDraft(monitor.preferences, revision: revision, integrations: monitor.integrationSettings)
            preview.neighbour = nil
        }
    }

    private func saveDraft(then review: (() -> Void)?) async {
        let change = draft
        guard !change.saveDecision(monitor).isBlocked, change.integrationProblem(monitor) == nil else { return }
        guard !saving else { return }
        saving = true
        defer { saving = false }
        saveError = nil
        if let key = directEdit {
            switch await monitor.saveKeyEdit(change.value, key: key, revision: change.revision) {
            case .applied, .savedForReview: break
            case .rejected:
                saveError = monitor.settingsError ?? "The pad or settings changed. Check this assignment again."
            }
            return
        }
        if change.includesFileReview {
            guard await monitor.savePreferences(change.value, revision: change.revision, confirming: change.review) else { return }
        }
        if change.changedIntegrations {
            do {
                try monitor.saveIntegrations(change.integrations, replacing: change.originalIntegrations)
            } catch {
                // Preserve a retryable local draft if the layout file already succeeded.
                if change.includesFileReview, let revision = monitor.settingsRevision {
                    draft = SettingsDraft(monitor.preferences, revision: revision, integrations: monitor.integrationSettings)
                    draft.integrations = change.integrations
                }
                saveError = (change.changedPreferences ? "Layout saved. " : "") + error.localizedDescription
                return
            }
        }
        review?()
        monitor.setEditing(false)
    }

    private func revertDraft() {
        draft.revert()
        saveError = nil
        preview.neighbour = nil
    }

    private func warning(for outcome: SettingsSaveDecision.Outcome) -> String? {
        if case .blocked(.busy) = outcome { return "Reading or saving preferences…" }
        if let message = monitor.settingsError { return message }
        switch outcome {
        case .write:
            return nil
        case .confirmConnection:
            return "Save confirms this connection only. Your preferences file stays unchanged."
        case .blocked(let reason):
            switch reason {
            case .busy, .unchanged, .confirmationError:
                return nil
            case .staleRevision:
                return draft.isDirty
                    ? "Preferences changed. Revert this draft, then reload the file."
                    : "Preferences changed. Reload before editing."
            case .reviewChanged:
                return "The pad changed. Check the layer order again in Device → App switching."
            case .noLayerSettings:
                return "Enable an app link or lighting setting before confirming the layer order."
            case .conflictingBinding(let pin):
                return "Remove the binding for \(pin.keyLabel) on layer \(pin.id.position.layer) before changing the cap."
            case .managed:
                return "Managed file. Edit the source and reload to make changes."
            case .keyHeld:
                return "Release all keys to save changes."
            case .changingLayer:
                return "Wait for the layer change before saving."
            case .layoutChanged:
                return "Saved layout changed. Review App switching and Lighting in Device settings."
            case .offline:
                return "Reload Input’s layout before changing layer settings."
            }
        }
    }

    private var displayPath: String {
        let path = (monitor.settingsURL.path as NSString).abbreviatingWithTildeInPath
        return path.count > 50 ? "…/" + monitor.settingsURL.pathComponents.suffix(2).joined(separator: "/") : path
    }
}
