import BeckonActions
import SwiftUI
import CreatorMicroMonitor

struct Keycap: View {
    let control: Control
    let pair: KeyPair?
    let legends: [KeyLegend]
    let pressed: Bool
    let flashed: Bool
    let selected: Bool
    let focused: Bool
    let reduceMotion: Bool
    var indicator: KeyIndicator? = nil
    var binding: KeyBinding? = nil
    let finish: CapFinish
    @Environment(\.padAppearance) private var appearance

    private var pressStyle: BindingLight? { binding?.light(for: .press) }
    private var defaultHold: Bool { indicator == .shortcut && pressStyle == nil }
    private var press: Color? {
        if defaultHold, let color = indicator?.color {
            return SavedLightEmission(rgb: color, strength: 1).color
        }
        return pressed && pressStyle == nil ? Color(red: 0.03, green: 0.64, blue: 0.51) : nil
    }

    private var ink: Color {
        if finish == .black { return .white }
        return defaultHold ? .black : Color(red: 0.08, green: 0.12, blue: 0.18)
    }

    private var dial: LinearGradient {
        let white = appearance.shell == .white
        return LinearGradient(stops: [
            .init(color: Color(white: white ? 1 : 0.31), location: 0),
            .init(color: Color(white: white ? 0.92 : 0.14), location: 0.46),
            .init(color: Color(white: white ? 0.60 : 0.04), location: 0.49),
            .init(color: Color(white: white ? 0.99 : 0.28), location: 0.52),
            .init(color: Color(white: white ? 0.73 : 0.09), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    private var flashTint: Color {
        guard let light = pressStyle else { return Color(red: 0.23, green: 0.91, blue: 0.70) }
        return light.pattern?.sample(at: 0, elapsed: 0) ?? .clear
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let radius = side * 0.21
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            ZStack {
                switch control {
                case .dial:
                    Circle().fill(dial).overlay(Circle().stroke(.white.opacity(0.16)))
                case .sensor:
                    let white = appearance.shell == .white
                    Circle().fill(Color(white: white ? 0.87 : 0.145))
                        .overlay(Circle().stroke(.gray.opacity(0.32), lineWidth: 2))
                        .overlay(Image(systemName: control.symbol).foregroundStyle((white ? Color.black : .white).opacity(0.65))
                            .font(.system(size: side * 0.31)))
                        .padding(side * 0.14)
                case .stick:
                    shape.fill(Color(white: 0.73).gradient)
                    Circle().fill(Color(white: 0.13).gradient)
                        .overlay(Circle().stroke(.black, lineWidth: 2))
                        .overlay(Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                            .font(.system(size: side * 0.35, weight: .medium)).foregroundStyle(.white.opacity(0.7)))
                        .padding(side * 0.09)
                case .key(let number):
                    KeycapSurface(finish: finish, side: side, press: press)
                    legendsView(side: side)
                        .padding(.horizontal, side * 0.08)
                        .offset(y: agentActivity?.focused == false ? side * 0.075 : 0)
                        .foregroundStyle(ink)
                    if legends.contains(where: { !$0.isGlyph && $0.symbol == nil }) {
                        Text(pair?.title ?? String(number))
                            .font(.system(size: side * 0.13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ink.opacity(0.70))
                            .padding(side * 0.10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if let activity = agentActivity {
                    let phase = KeyIndicator.agent(.init(phase: activity.phase, focused: false))
                    AgentKeyBadge(phase: activity.phase, color: phase.light(for: binding)?.color, side: side)
                        .padding(max(3, side * 0.08))
                }
            }
            .overlay(alignment: .bottom) {
                if agentActivity?.focused == true {
                    AgentFocusBadge(side: side).padding(.bottom, max(2, side * 0.055))
                }
            }
            .compositingGroup()
            .shadow(color: .black.opacity(finish == .frosted ? 0.18 : 0.6),
                    radius: pressed ? 0 : 2, y: pressed ? 0 : 3)
            .overlay {
                if selected {
                    let rim = defaultHold ? Color.red : .blue
                    shape.stroke(.white, lineWidth: 1.5)
                        .background(shape.stroke(rim, lineWidth: 6))
                        .shadow(color: rim.opacity(pressed ? 1 : 0.6), radius: pressed ? 8 : 3)
                }
            }
            .overlay {
                if flashed && !pressed && indicator != .shortcut {
                    shape.inset(by: 3).stroke(flashTint, lineWidth: 3)
                }
            }
            .overlay {
                if focused {
                    shape.inset(by: 4).stroke(.white, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                }
            }
            .offset(y: pressed && !reduceMotion ? 2 : 0)
        }
    }

    private var agentActivity: ActionActivity? {
        guard !pressed, case .agent(let activity) = indicator else { return nil }
        return activity
    }

    @ViewBuilder private func legendsView(side: CGFloat) -> some View {
        if legends.count == 2 && pair?.vertical == true {
            VStack(spacing: side * 0.14) { labels(side: side) }
        } else {
            HStack(spacing: side * 0.08) { labels(side: side) }
        }
    }

    private func labels(side: CGFloat) -> some View {
        ForEach(legends.indices, id: \.self) { index in
            let legend = legends[index]
            VStack(spacing: side * 0.06) {
                if let artwork = legend.artwork {
                    ArtworkView(artwork: artwork).frame(width: side * 0.41, height: side * 0.41)
                } else if let symbol = legend.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: side * (legend.isGlyph ? 0.38 : 0.26), weight: .medium))
                }
                if !legend.title.isEmpty {
                    Text(legend.title)
                        .font(.system(size: side * (legend.isGlyph ? 0.44 : legend.symbol == nil ? 0.22 : 0.16),
                                      weight: .semibold, design: .rounded))
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.top, legend.isGlyph ? 0 : side * 0.10)
            .frame(maxWidth: .infinity)
        }
        .accessibilityHidden(true)
    }

}
