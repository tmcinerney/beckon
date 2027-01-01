import SwiftUI
import CreatorMicroMonitor

let gestureWarning = "Shortcuts on the pad or in other apps can still run during this test."

extension AssignmentOwner {
    var caption: some View {
        Text(rawValue).font(.callout).foregroundStyle(.secondary)
    }
}

extension RehearsalEligibility {
    var reason: String? {
        switch self {
        case .eligible: return nil
        case .invalidKey: return "Choose a key on this layer."
        case .vendorIntegration(let key):
            return "Gesture testing is unavailable for Key \(key)."
        case .deviceMacro(let key):
            return "Key \(key) runs a macro on the pad."
        case .noAPISignal(let key):
            return "To assign Key \(key) in Beckon, give it its own API action in Input."
        case .sharedRoute(let key, _, let otherKey):
            let other = otherKey.map { "Key \($0)" } ?? "another control"
            return "Key \(key) and \(other) send the same signal. Beckon can’t tell them apart. Give each a separate action in Input."
        }
    }
}

struct ControlInspection {
    let presentation: ControlPresentation
    let position: LayerPosition
    let layer: PadLayer?
    let key: PhysicalKey?
    let pressed: Bool
    let lastDuration: Int?
    let count: Int?

    let readOnly: Bool

    init(session: MonitorSession, position: LayerPosition, presentation: ControlPresentation,
         displayedLayer: PadLayer? = nil, readOnly: Bool = false) {
        self.readOnly = readOnly
        self.presentation = presentation
        self.position = position
        layer = displayedLayer ?? session.layout?[position]
        let key = presentation.id.key(on: position).map(session.canonical)
        self.key = key
        pressed = presentation.isPressed(in: session, at: position)
        lastDuration = !readOnly && presentation.canObserve ? key.flatMap { session.durations[$0] } : nil
        count = !readOnly && presentation.canObserve ? key.map { session.counts[$0, default: 0] } : nil
    }
}

struct ControlInspector<Assignment: View>: View {
    let inspection: ControlInspection
    @Binding var selectedSector: Int
    let testing: Bool
    let showsPhysicalFeedback: Bool
    let canTest: Bool
    let startTest: (PhysicalKey) -> Void
    @ViewBuilder let assignment: () -> Assignment

    var body: some View {
        let presentation = inspection.presentation
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                heading
                presentation.owner?.caption
            }
            if presentation.id == .stick || presentation.id == .dial {
                ControlAssignments(control: presentation.id, layer: inspection.layer, selectedSector: $selectedSector)
            } else {
                assignment()
                keyDetails
            }
        }
    }

    private var heading: some View {
        let presentation = inspection.presentation
        return HStack(spacing: 9) {
            Image(systemName: presentation.id.symbol).font(.title2).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(presentation.inspectionTitle).font(.title2.weight(.semibold))
            Spacer()
            if showsPhysicalFeedback && inspection.pressed {
                Label("On pad · Down", systemImage: "arrow.down.circle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(Color.teal)
            } else if let cap = presentation.pair {
                Text(cap.label).foregroundStyle(.secondary)
            } else if let layer = inspection.layer {
                Text(layer.name).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var keyDetails: some View {
        let presentation = inspection.presentation
        return VStack(alignment: .leading, spacing: 12) {
            let showsName = presentation.eligibility != .eligible || inspection.position.bindingRestriction != nil
            if showsName {
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                    if presentation.members.isEmpty {
                        Text(presentation.detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if presentation.owner == .chatGPT {
                VStack(alignment: .leading, spacing: 6) {
                    Text("In Beckon, choose Stop listening. Then use ChatGPT Desktop → Settings → Codex Micro (Creator Micro in some versions) to configure this control.")
                    Text("To return to Beckon, quit ChatGPT Desktop and choose Start listening or Try again in Beckon.")
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let count = inspection.count {
                HStack(spacing: 20) {
                    PreviewMetric(title: "Completed", value: count == 1 ? "1 press" : "\(count) presses")
                        .help("Completed presses for this key on this layer.")
                    Divider().frame(height: 32)
                    PreviewMetric(title: "Last duration", value: inspection.lastDuration.map(pressDuration) ?? "—")
                }
                .padding(.vertical, 11).padding(.horizontal, 14)
                .background(Color.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 11))
            }
            if presentation.trackingPaused {
                Label("Last known layout. Press tracking paused.", systemImage: "pause.circle")
                    .foregroundStyle(.secondary)
            } else if let key = inspection.key, !testing, !inspection.readOnly {
                if presentation.eligibility == .eligible {
                    Button("Test gestures") { startTest(key) }
                        .controlSize(.small)
                        .disabled(!canTest)
                        .help(gestureWarning)
                        .accessibilityHint(gestureWarning)
                } else if presentation.owner != .chatGPT, let reason = presentation.eligibility?.reason {
                    Text(reason).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if presentation.canObserve {
                    Label("Gesture test unavailable", systemImage: "info.circle").foregroundStyle(.secondary)
                }
            }
            if !presentation.members.isEmpty && !testing {
                Divider()
                DisclosureGroup("Input mapping") {
                    ForEach(presentation.members) { member in
                        if !showsName || presentation.members.count > 1 {
                            LabeledContent("Key \(member.id)", value: member.name)
                        }
                        Text([member.code, member.detail].filter { !$0.isEmpty }.joined(separator: " · "))
                            .textSelection(.enabled).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.callout)
                .id(inspection.key)
            }
        }
    }
}
