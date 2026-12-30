import SwiftUI
import CreatorMicroMonitor

@MainActor
struct PadWindowHeader: View {
    @ObservedObject var monitor: PadMonitor
    @ObservedObject var listening: PreviewListeningLifecycle
    let switching: Bool
    private var session: MonitorSession { monitor.session }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.3x3.fill")
                .font(.title2).foregroundStyle(.white)
                .frame(width: 35, height: 35)
                .background(Color.blue.gradient, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text("Creator Micro 2").font(.title3.weight(.semibold))
                HStack(spacing: 5) {
                    Circle().fill(session.link == .connected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                    Text(listening.notice ?? session.label).lineLimit(1)
                    if let power = session.power, let percent = power.percent {
                        Text("·  \(percent)%").monospacedDigit()
                            .help("Battery at last check · \(power.summary)")
                            .accessibilityLabel("Battery at last check · \(power.summary)")
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            DeviceActivityButton(monitor: monitor)
            Button(action: monitor.reloadLayout) {
                Label("Reload layout", systemImage: "arrow.clockwise")
            }
            .accessibilityLabel("Reload layout")
            .help("Restart listening, check the active layer, and reread the saved Input layout and Beckon preferences.")
            .disabled(!session.link.running || monitor.settingsBusy || monitor.editing || switching)
            Button(action: listening.toggle) {
                Label(listening.willResume ? "Stop listening" : session.link.buttonTitle,
                      systemImage: session.link.running || listening.willResume ? "stop.fill" : "play.fill")
                    .frame(minWidth: 109)
            }
            .disabled(monitor.editing || (listening.suspended && !listening.willResume))
            .keyboardShortcut("l", modifiers: [.command])
        }.padding(.horizontal, 20).frame(height: 67)
    }
}

@MainActor
struct PadWindowFooter: View {
    @ObservedObject var monitor: PadMonitor
    @ObservedObject var bindings: BindingService
    @ObservedObject var recovery: ActionRecovery
    let device: DevicePresentation
    let showingHardware: Bool
    let switching: Bool
    let showAccess: () -> Void
    let configure: (PadSettings.Page) -> Void
    private var session: MonitorSession { monitor.session }
    private var bindingRestriction: String? {
        device.layout?[device.position] == nil ? nil : device.position.bindingRestriction
    }

    @ViewBuilder var body: some View {
        if let notice = bindings.releaseNotice, bindings.heldKey == nil {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(notice).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Dismiss", action: bindings.dismissNotice).controlSize(.small)
            }.font(.callout).padding(.horizontal, 20).padding(.vertical, 5)
            Divider()
        }
        if monitor.editing {
            Label("Actions pause while you edit. Save or cancel to continue.", systemImage: "pause.circle")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 47, alignment: .leading).padding(.horizontal, 20)
        } else if let issue = device.issue, device.readOnly, session.link != .connected || !session.needsLayoutCheck {
            HStack {
                Label(issue.guidance, systemImage: issue.symbol).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if session.link == .needsAccess { Button("Input Monitoring…", action: showAccess) }
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 20).padding(.vertical, 9).frame(minHeight: 47)
        } else {
            footer
        }
    }

    private var footer: some View {
        let status = PreviewStatus(monitor: monitor, bindings: bindings)
        let guidance = recovery.checking ? "Checking this pad and your saved keys…" : recovery.notice
        let summary = status.footer(hint: hint ?? "", activeLayer: showingHardware ? nil : session.active.flatMap { session.layout?[$0]?.name })
        let message = [guidance, summary.isEmpty ? nil : summary, bindingRestriction].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 7) {
            if session.link == .needsAccess {
                Label(message, systemImage: "hand.raised")
                Spacer(minLength: 4)
                Button("Input Monitoring…", action: showAccess)
            } else {
                BindingControls(bindings: status.bindings,
                                status: message.isEmpty ? "Choose a layer, then a control to see its assignment." : message,
                                canConfigure: !monitor.settingsBusy && monitor.testKey == nil,
                                showEnable: !monitor.browsing && !monitor.profileBindings.isEmpty,
                                missingTargets: monitor.profileBindings.count > bindings.active.count,
                                pause: monitor.pauseBindings, review: monitor.beginBindingReview)
                if status.needsLayerReview && (monitor.needsReview || !status.bindings.canReview) {
                    Button(monitor.needsReview ? "Review settings…" : "Review layer order…") {
                        let lightingOnly = monitor.needsReview && !monitor.preferences.hasAppLinks && !monitor.preferences.hasCustomLinks
                        configure(lightingOnly ? .lights : .apps)
                    }
                    .disabled(monitor.settingsBusy || switching)
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 7).frame(minHeight: 47)
    }

    private var hint: String? {
        if let error = monitor.settingsError { return error }
        if monitor.testKey != nil { return gestureWarning }
        switch session.link {
        case .stopped: return "Listening stopped. Start again to observe the pad."
        case .waiting: return "Connect over USB or wake a paired Bluetooth pad."
        case .needsAccess:
            return "In System Settings → Privacy & Security → Input Monitoring, enable Beckon, then try again."
        case .otherController: return DeviceIssue.controllerGuidance
        case .unavailable: return "Couldn’t open the pad interface. Check the connection and try again."
        case .multiple: return "More than one connection detected. Leave just one active."
        case .connected: break
        }
        switch session.layoutProblem {
        case .missing: return "No saved layout found. Set up this pad in Input, then reload."
        case .ambiguous: return "Couldn’t match this pad to one saved layout. Showing raw events only."
        case .invalid, .changed: return "Saved layout unavailable or changing. Reload after Input finishes saving."
        case nil: break
        }
        if let browsed = monitor.browsedPosition {
            if session.layout?[browsed] == nil {
                return "The browsed layer is unavailable. Showing the first saved layer."
            }
            return bindingRestriction == nil ? "Return to the pad to use these keys." : nil
        }
        switch session.control {
        case .layoutChanged: return "Input’s saved layout changed or is unavailable. Reload before switching or testing."
        case .reading: return "Checking the current layer on the pad…"
        case .changing(let target, _): return "Switching to layer \(target.layer)… Waiting for the pad to confirm."
        case .unconfirmed: return "Couldn’t confirm the layer. Reload to read the pad again."
        case .different: return "The pad reported a different layer. Showing its actual selection."
        case .rejected: return "The pad declined the change. The previous layer is still selected."
        case .browseOnly: return "This pad could not be verified for switching. Browse the saved layers or reconnect."
        case .ready: break
        }
        guard let active = session.active else { return "Tap the round layer sensor once to identify the current layer." }
        guard session.layout?[active] != nil else { return "Reported layer missing from the saved layout. Reload to check again." }
        if session.keyHeld && bindings.heldKey == nil { return "Release the key before changing layers." }
        return nil
    }
}
