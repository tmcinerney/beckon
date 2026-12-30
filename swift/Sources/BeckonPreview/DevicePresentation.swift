import CreatorMicroMonitor
import SwiftUI

/// This copy is only for drawing. Offline data never becomes the monitor's
/// connected layout, and a viewed layer is never a hardware selection.
struct DevicePresentation {
    let layout: InputLayout?
    let position: LayerPosition
    let readOnly: Bool
    let issue: DeviceIssue?

    init(session: MonitorSession, cached: Result<InputLayout, InputLayout.Problem>?,
         viewed: LayerPosition?, reported: LayerPosition) {
        let connected = session.link == .connected
        let allowCache = !connected && session.link != .multiple && !session.needsLayoutCheck
        let saved = allowCache ? (try? cached?.get()) : nil
        let layout = session.link == .multiple ? nil : (session.layout ?? saved)
        self.layout = layout
        let current = viewed ?? reported
        position = layout?[current] != nil ? current : LayerPosition(profile: 0, layer: 1)
        readOnly = !connected || session.needsLayoutCheck || session.active == nil ||
            session.control == .browseOnly || session.active.map { layout?[$0] == nil } == true
        issue = DeviceIssue(session: session, cached: cached)
    }
}

struct DeviceIssue {
    static let controllerTitle = "Listening blocked"
    static let controllerGuidance = "Quit ChatGPT Desktop or Input if open, or stop another Beckon listener, then choose Try again."

    let symbol: String
    let title: String
    let guidance: String

    init?(session: MonitorSession, cached: Result<InputLayout, InputLayout.Problem>?) {
        switch session.link {
        case .waiting:
            symbol = "cable.connector"
            title = "Waiting for your Micro"
            if case .failure(.ambiguous) = cached {
                guidance = "More than one saved layout was found. Connect your Micro to identify the right one."
            } else if case .failure(let error) = cached, error != .missing {
                guidance = "The saved Input layout couldn’t be read. Connect over USB or wake the paired pad to try again."
            } else {
                guidance = "Connect over USB or wake your paired Bluetooth pad. Beckon will reconnect automatically."
            }
        case .stopped:
            symbol = "pause.circle"
            title = "Listening stopped"
            guidance = "Start listening to use the pad. Your saved assignments are still here."
        case .multiple:
            symbol = "square.stack.3d.up"
            title = "Multiple pads detected"
            guidance = "Leave one connection active so Beckon can identify the right pad."
        case .otherController:
            symbol = "rectangle.on.rectangle"
            title = Self.controllerTitle
            guidance = Self.controllerGuidance
        case .needsAccess:
            symbol = "hand.raised"
            title = "Input Monitoring required"
            guidance = "Allow Beckon in System Settings → Privacy & Security → Input Monitoring, then choose Try again."
        case .unavailable:
            symbol = "exclamationmark.triangle"
            title = "Can’t open the pad"
            guidance = "Check the cable or Bluetooth connection, then choose Try again."
        case .connected:
            symbol = "square.grid.3x3"
            if session.needsLayoutCheck {
                title = "Checking the layout"
                guidance = "If your settings changed, reload the layout when you finish editing."
            } else if session.layout == nil {
                switch session.layoutProblem {
                case .missing, nil:
                    title = "No saved layout"
                    guidance = "Set up this pad in Input. Quit Input when it finishes syncing, then reload the layout."
                case .ambiguous:
                    title = "Can’t identify this layout"
                    guidance = "Check that Input shows this Micro and the correct layout. Quit Input, then reload the layout."
                case .invalid, .changed:
                    title = "The layout couldn’t be read"
                    guidance = "Wait for Input to finish saving, quit Input and reload the layout."
                }
            } else if session.control == .browseOnly {
                title = "Saved layout only"
                guidance = "Reconnect your Micro to verify it before switching layers or using bindings."
            } else if session.active == nil {
                title = "Waiting for the active layer"
                guidance = "Tap the round layer sensor if the pad doesn’t report its layer."
            } else {
                return nil
            }
        }
    }
}

struct DevicePlaceholder: View {
    let issue: DeviceIssue
    let showAccess: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: issue.symbol).font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            Text(issue.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(issue.guidance).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 370)
            if let showAccess { Button("Input Monitoring…", action: showAccess) }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
