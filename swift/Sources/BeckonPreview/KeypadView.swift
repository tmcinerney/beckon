import SwiftUI
import CreatorMicroMonitor

struct KeypadView: View {
    let session: MonitorSession
    let position: LayerPosition
    @Binding var selection: Control
    let controls: ControlLayoutPresentation
    var layoutOnly = false
    var showPhysicalFeedback = true
    var lightsVisible = false
    var lightsPaused = false
    var trial = LightingTrial()
    var indicators: [PhysicalKey: KeyIndicator] = [:]
    var preferences = PadPreferences()
    var showAgentLights = false
    var editorLabels: [Int: String]?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.padAppearance) private var appearance
    @State private var pulses: [PhysicalKey: FastPressFeedback] = [:]
    @State private var lastReadingID: Int?
    @FocusState private var focused: Control?

    private func indicator(for cap: ControlPresentation) -> KeyIndicator? {
        guard observing, session.control == .ready, !cap.trackingPaused,
              let key = cap.id.key(on: position) else { return nil }
        return indicators[session.canonical(key)]
    }

    private func binding(for cap: ControlPresentation) -> KeyBinding? {
        guard let key = cap.id.key(on: position) else { return nil }
        return preferences.binding(for: key)
    }

    private func isPressed(_ cap: ControlPresentation) -> Bool {
        observing && (cap.isPressed(in: session, at: position) || indicator(for: cap) == .press)
    }

    private var observing: Bool {
        !layoutOnly && showPhysicalFeedback && session.link == .connected && session.active == position
    }

    private func finish(_ cap: ControlPresentation) -> CapFinish {
        CapPosition(cap).map(appearance.finish(for:)) ?? .black
    }

    private func face(_ cap: ControlPresentation, pitch: CGFloat, gap: CGFloat) -> some View {
        let pressed = isPressed(cap)
        let indicator = indicator(for: cap)
        let activity = indicator == .press ? nil : indicator?.label
        let editorTitle = cap.id.key(on: position).flatMap { editorLabels?[$0.number] }
        let editVerb = position.bindingRestriction == nil ? "Edit" : "Inspect"
        let title = cap.pair?.label ?? cap.title
        let description = editorTitle ?? cap.accessibilityValue(pressed: pressed)
        let pulseKey = cap.id.key(on: position).map(session.canonical)
        let pulse = observing ? pulseKey.flatMap { pulses[$0] } : nil
        return Button { selection = cap.id } label: {
            Keycap(control: cap.id, pair: cap.pair, legends: cap.legends,
                   pressed: pressed, flashed: pulse != nil, selected: cap.contains(selection),
                   focused: focused == cap.id, reduceMotion: reduceMotion, indicator: indicator,
                   binding: binding(for: cap), finish: finish(cap))
                .frame(width: pitch * cap.columns - gap, height: pitch * cap.rows - gap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(layoutOnly && cap.id == .sensor || editorLabels != nil && editorTitle == nil)
        .focused($focused, equals: cap.id)
        .accessibilityLabel(editorTitle == nil ? cap.title : "\(editVerb) \(title)")
        .accessibilityValue([description, activity].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(cap.contains(selection) ? .isSelected : [])
        .accessibilityHint(editorTitle != nil ? "Choose a key without switching the pad." :
            layoutOnly && cap.id.key(on: position) != nil ? "Choose this key for layout changes." : "Inspect the saved assignment.")
        .help([editorTitle.map { "\(title) · \($0)" } ?? cap.help, activity].compactMap { $0 }.joined(separator: " · "))
        .task(id: pulse?.id) {
            guard let pulse else { return }
            try? await Task.sleep(nanoseconds: 240_000_000)
            if !Task.isCancelled, pulses[pulse.key]?.id == pulse.id {
                pulses[pulse.key] = nil
            }
        }
    }

    var body: some View {
        let feedback = PressFeedbackSnapshot(session: session, position: position,
                                             enabled: !layoutOnly && showPhysicalFeedback)
        let lighting = DisplayLighting(saved: controls.lighting, trial: trial)
        let playing = DisplayLighting.shouldAnimate(in: session, visible: lightsVisible,
                                                    paused: lightsPaused, reduceMotion: reduceMotion)
        let visibleCaps = controls.faces
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let gap = side * 0.013
            let pitch = side * 0.184
            ZStack {
                LightingFrames(playing: playing && lighting.ring?.style.moves == true) { elapsed in
                    PadHousing(side: side, underglow: lighting.ring, elapsed: elapsed)
                }
                // The light sits behind the key material. Labels and badges stay
                // outside the animation and keep their contrast at peak brightness.
                if lighting.keys != nil || lighting.selectedKey != nil || showAgentLights || !indicators.isEmpty {
                    backlights(lighting, playing: playing, caps: visibleCaps, side: side, pitch: pitch, gap: gap)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                ForEach(visibleCaps) { cap in
                    face(cap, pitch: pitch, gap: gap)
                        .position(cap.center(side: side, pitch: pitch))
                }
            }
            .frame(width: side, height: side)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear { lastReadingID = feedback.latestID }
        .onChange(of: feedback, perform: updateFeedback)
        .onChange(of: showPhysicalFeedback) { _ in pulses.removeAll() }
        .onChange(of: position) { _ in pulses.removeAll() }
        .onChange(of: controls.caps) { _ in pulses.removeAll() }
    }

    private func backlights(_ lights: DisplayLighting, playing: Bool, caps: [ControlPresentation],
                            side: CGFloat, pitch: CGFloat, gap: CGFloat) -> some View {
        let samples = caps.compactMap { cap -> KeyLight? in
            guard case .key = cap.id,
                  let pattern = lights.pattern(selected: cap.contains(selection), indicator: indicator(for: cap),
                                               showAgentLights: showAgentLights, binding: binding(for: cap)) else { return nil }
            let center = cap.center(side: side, pitch: pitch)
            return KeyLight(id: cap.id, pattern: pattern, turn: cap.turn, frosted: finish(cap) == .frosted,
                            size: CGSize(width: pitch * cap.columns - gap, height: pitch * cap.rows - gap),
                            center: CGPoint(x: center.x, y: center.y + (isPressed(cap) && !reduceMotion ? 2 : 0)))
        }
        return LightingFrames(playing: playing && samples.contains { $0.pattern.style.moves }) { elapsed in
            ZStack {
                ForEach(samples) { light in
                    let color = light.pattern.sample(at: light.turn, elapsed: elapsed)
                    let shape = RoundedRectangle(cornerRadius: (pitch - gap) * 0.21, style: .continuous)
                    ZStack {
                        if light.frosted { shape.fill(color) }
                        shape.stroke(color, lineWidth: 4)
                            .shadow(color: color.opacity(0.84), radius: 3)
                    }
                    .frame(width: light.size.width, height: light.size.height)
                    .position(light.center)
                }
            }
        }
    }

    private struct KeyLight: Identifiable {
        let id: Control
        let pattern: LightPattern
        let turn: Double
        let frosted: Bool
        let size: CGSize
        let center: CGPoint
    }

    private func updateFeedback(_ snapshot: PressFeedbackSnapshot) {
        let previousID = lastReadingID ?? 0
        lastReadingID = snapshot.latestID
        guard snapshot.latestID != nil, snapshot.enabled else {
            pulses.removeAll()
            return
        }
        if let interruption = snapshot.interruptionID, interruption > previousID { pulses.removeAll() }
        for feedback in snapshot.releases.reversed() where feedback.id > previousID {
            pulses[feedback.key] = feedback
        }
    }

}
