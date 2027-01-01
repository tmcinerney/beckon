import CreatorMicroMonitor

extension MonitorSession {
    var needsLayoutCheck: Bool {
        capAttributionSuspended || control == .layoutChanged
    }

    func menuStatus(browsing: Bool, reading: Bool = false) -> String {
        guard link == .connected else { return label }
        var state = label
        if let active { state += " · Layer \(active.layer)" }
        if needsLayoutCheck {
            state += reading && control != .layoutChanged ? " · Reading layout" : " · Check layout"
        }
        if browsing { state += " · Browse" }
        return state
    }

    var label: String {
        switch link {
        case .connected: return (transport?.rawValue ?? "Pad") + " connected"
        case .stopped: return "Stopped"
        case .waiting: return "Waiting for pad"
        case .multiple: return "Multiple connections"
        case .otherController: return DeviceIssue.controllerTitle
        case .unavailable: return "Connection unavailable"
        case .needsAccess: return "Input Monitoring required"
        }
    }
}

/// The monitor decides when the active profile can be reviewed.
enum LayerOrderReview {
    case unnecessary
    case available(MappingReview)
    case blocked(String)

    @MainActor init(monitor: PadMonitor, preferences: PadPreferences) {
        guard preferences.hasActiveLayerSettings,
              !monitor.mappingConfirmed || !preferences.hasSameLinks(as: monitor.preferences),
              !preferences.needsReview(for: monitor.session.layout) else {
            self = .unnecessary
            return
        }
        if let review = monitor.mappingReview {
            self = .available(review)
        } else {
            self = .blocked(Self.blockingMessage(monitor))
        }
    }

    var canReview: Bool {
        if case .available = self { return true }
        return false
    }

    var guidance: String? {
        if case .blocked(let message) = self { return message }
        return nil
    }

    @MainActor private static func blockingMessage(_ monitor: PadMonitor) -> String {
        let session = monitor.session
        guard session.link == .connected else { return "Connect the pad to review the layer order." }
        if monitor.settingsBusy { return "Wait for Beckon to finish reading or saving preferences." }
        if session.needsLayoutCheck { return "Reload the saved layout before reviewing the layer order." }
        if let active = session.active, let browsed = monitor.browsedPosition, browsed.profile != active.profile {
            return "Return to the pad to review the active profile’s layer order."
        }
        if session.keyHeld { return "Release all keys to review the layer order." }
        switch session.control {
        case .reading, .changing:
            return "Wait for the pad to report its active layer before reviewing the layer order."
        case .unconfirmed, .different, .rejected:
            return "Reload to check the active layer before reviewing the layer order."
        case .browseOnly:
            return "Reconnect the pad to review the layer order."
        case .layoutChanged, .ready:
            guard let active = session.active else { return "Tap the layer sensor to identify the active layer." }
            if session.layout?[active] == nil { return "Reload the saved layout before reviewing the layer order." }
            return "Wait for the pad to report its active layer before reviewing the layer order."
        }
    }
}

extension PadPreferences {
    var hasLightingOverrides: Bool { hasKeyLighting || bluetoothGlow != .device || usbGlow != .device }

    var orderConsent: String {
        switch (hasAppLinks, hasLightingOverrides) {
        case (true, true): "I checked the order. Enable app linking and pad lights."
        case (true, false): "I checked the order. Enable app linking."
        case (false, true): "I checked the order. Enable pad lights."
        case (false, false): "I checked the layer order."
        }
    }

    var staleLayerSettingsMessage: String {
        if hasCustomLinks {
            return "Saved layout changed. Reset layer settings in Device → App switching, then review the new order."
        }
        if hasKeyLighting {
            let actions = hasAppLinks ? "turn off app linking, " : ""
            return "Saved layout changed. In Settings, " + actions + "set lighting to Device and key feedback to Off before reviewing the new layer order."
        }
        return switch (hasAppLinks, hasLightingOverrides) {
        case (true, true): "Saved layout changed. Turn off both linking directions and set Lighting to Device before reviewing the new layer order."
        case (true, false): "Saved layout changed. Turn off app linking before reviewing the new layer order."
        default: "Saved layout changed. Set Lighting to Device before reviewing the new layer order."
        }
    }
}

/// Independent summaries are shared by the window footer and the menu.
struct PreviewStatus {
    let bindings: BindingPresentation
    let linking: String?
    let lighting: String?
    let needsLayerReview: Bool
    let actionWarning: String?
    private let orderGuidance: String?

    @MainActor init(monitor: PadMonitor, bindings: BindingService) {
        let session = monitor.session
        let preferences = monitor.preferences
        self.bindings = BindingPresentation(
            positions: bindings.active.map(\.id.position),
            result: bindings.result,
            active: session.active,
            layout: session.layout,
            configured: !monitor.profileBindings.isEmpty,
            canReview: monitor.canReviewBindings
        )

        if case .failed(let reason) = bindings.result, reason != bindings.releaseNotice {
            actionWarning = reason
        } else if bindings.enabled, bindings.active.count < monitor.profileBindings.count,
                  monitor.recovery.notice == nil {
            let enabled = Set(bindings.active.map(\.id))
            let providers = Set(monitor.profileBindings.filter { !enabled.contains($0.id) }
                .map { bindings.providerName(for: $0.target) })
            actionWarning = providers.sorted().joined(separator: ", ") + " bindings paused. Open Beckon to review."
        } else {
            actionWarning = nil
        }

        let stale = monitor.needsReview || session.control == .layoutChanged ||
            (session.capAttributionSuspended && !monitor.settingsBusy)
        let ready = monitor.layerActionsReady
        let orderReview = LayerOrderReview(monitor: monitor, preferences: preferences)
        let confirm = orderReview.canReview
        needsLayerReview = confirm || monitor.needsReview
        orderGuidance = session.link == .connected && !stale ? orderReview.guidance : nil

        if preferences.hasAppLinks {
            let direction = switch (preferences.followApplications, preferences.focusLinkedApplications) {
            case (true, true): "Two-way app linking"
            case (true, false): "Following linked apps"
            default: "Layers focus running apps"
            }
            if !ready {
                let directions = switch (preferences.followApplications, preferences.focusLinkedApplications) {
                case (true, true): "both directions"
                case (true, false): "app to pad"
                default: "pad to app"
                }
                let reason = stale ? " · Review the saved layout" : confirm ? " · Confirm layer order" : ""
                linking = "App linking paused (\(directions))" + reason
            } else {
                let feedback: String? = switch monitor.appFocusResult {
                case .closed(let app): "\(app) is closed. The pad switched layers."
                case .ambiguous(let app): "Multiple copies of \(app) are running. Focus stayed where it was."
                case .declined(let app): "The pad switched layers, but macOS didn’t bring \(app) forward."
                default: nil
                }
                linking = [direction, feedback].compactMap { $0 }.joined(separator: " · ")
            }
        } else {
            linking = nil
        }

        let transports: [Transport] = [.bluetooth, .usb]
        let overrides = transports.filter { preferences.glow(for: $0) != .device || preferences.keyLighting(for: $0) != .off }
        let names = overrides.map(\.rawValue).joined(separator: " and ")
        if overrides.isEmpty {
            lighting = nil
        } else if stale && linking == nil {
            lighting = "\(names) lighting paused · Review the saved layout"
        } else if confirm && linking == nil {
            lighting = "Confirm layer order for \(names) lighting"
        } else if !ready || stale || confirm {
            // App linking already names the shared layer check.
            lighting = "\(names) lighting paused"
        } else {
            let active = overrides.filter { $0 == session.transport }
            lighting = active.isEmpty ? nil : active.map { transport in
                let mode = preferences.glow(for: transport)
                let keys = preferences.keyLighting(for: transport)
                var parts = [String]()
                if mode != .device {
                    parts.append(mode.title)
                    if let status = monitor.glowStatus { parts.append(status.description) }
                }
                if keys != .off {
                    parts.append(bindings.enabled ? keys.title : "Key feedback paused")
                    if let status = monitor.keyLightReport?.status, status == .unavailable || status == .rejected || status == .unconfirmed {
                        parts.append(status.keyDescription)
                    }
                }
                return "\(transport.rawValue) lighting · " + parts.joined(separator: " · ")
            }.joined(separator: " · ")
        }
    }

    var menuDetails: [String?] {
        if let linking {
            return [bindings.summary, [linking, orderGuidance].compactMap { $0 }.joined(separator: " · "), lighting]
        }
        if let lighting {
            return [bindings.summary, nil, [lighting, orderGuidance].compactMap { $0 }.joined(separator: " · ")]
        }
        return [bindings.summary, nil, nil]
    }

    func footer(hint: String, activeLayer: String? = nil) -> String {
        let context = orderGuidance ?? hint
        let feedback = bindings.feedback ?? actionWarning
        let keys = activeLayer.flatMap { name in bindings.summary.map { "\(name) · \($0)" } } ?? bindings.summary
        return [feedback, keys, linking, lighting, context.isEmpty ? nil : context]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

struct BindingPresentation {
    let summary: String?
    let feedback: String?
    let symbol: String
    let enabled: Bool
    let canReview: Bool

    init(positions: [LayerPosition], result: BindingService.Result?, active: LayerPosition?,
         layout: InputLayout?, configured: Bool, canReview: Bool) {
        enabled = !positions.isEmpty
        self.canReview = canReview
        let count = positions.count(where: { $0 == active })
        if count > 0 {
            summary = count == 1 ? "1 binding on this layer" : "\(count) bindings on this layer"
        } else if let position = positions.first {
            let quantity = positions.count == 1 ? "1 binding" : "\(positions.count) bindings"
            if positions.allSatisfy({ $0 == position }) {
                let name = layout?[position]?.name ?? ""
                summary = "\(quantity) on \(name.isEmpty ? "layer \(position.layer)" : name)"
            } else {
                summary = "\(quantity) on other layers"
            }
        } else {
            summary = configured ? "Bindings paused" : nil
        }

        feedback = switch result {
        case .switching(let name): "Running \(name)…"
        case .focused(let name): "Selected \(name) · App in foreground"
        case .selectedInBackground(let name): "Selected in the background · \(name)"
        case .completed(let name): "Completed · \(name)"
        case .submitted(let name): "Request submitted · \(name)"
        case .failed(let reason): reason
        case .holding(let name): "Shortcut held · \(name)"
        case .released(let name): "Shortcut released · \(name)"
        case .requires(let gesture): gesture.guidance
        case .held: "Held key. Tap for less than half a second to run its action."
        case .busy: "An action is still running. The next tap was skipped."
        case nil: nil
        }
        switch result {
        case .failed: symbol = "exclamationmark.triangle"
        case .selectedInBackground: symbol = "macwindow.on.rectangle"
        default: symbol = enabled ? "bolt.fill" : "info.circle"
        }
    }
}

extension PadLink {
    var buttonTitle: String {
        if self == .needsAccess || self == .unavailable || self == .otherController { return "Try again" }
        return running ? "Stop listening" : "Start listening"
    }
}

extension LayerControl {
    var traceLabel: String {
        switch self {
        case .browseOnly: return "browse"
        case .layoutChanged: return "layoutChanged"
        case .reading: return "reading"
        case .ready: return "ready"
        case .changing(let target, _): return "changing-\(target.layer)"
        case .unconfirmed: return "unconfirmed"
        case .different: return "different"
        case .rejected: return "rejected"
        }
    }
}
