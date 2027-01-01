import SwiftUI
import CreatorMicroMonitor

struct PadHousing: View {
    let side: CGFloat
    let underglow: LightPattern?
    var elapsed: TimeInterval = 0
    @Environment(\.padAppearance) private var appearance

    private var white: Bool { appearance.shell == .white }
    private var frame: LinearGradient {
        let stops: [Double] = if appearance.frostedFrame {
            white ? [0.98, 0.83, 0.95] : [0.58, 0.34, 0.49]
        } else {
            white ? [1, 0.76, 0.97] : [0.40, 0.13, 0.31]
        }
        return LinearGradient(colors: stops.map { Color(white: $0) },
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        let rim = RoundedRectangle(cornerRadius: side * 0.126, style: .continuous)
        let light = underglow?.ring(at: elapsed)
        return ZStack {
            if let light {
                halo(rim, color: light, radius: side * 0.061)
                    .offset(y: side * 0.020)
            }
            rim.fill(Color(white: white ? 0.57 : 0.12)).offset(y: side * 0.017)
                .shadow(color: .black.opacity(0.25), radius: 13, y: 7)
            rim.fill(frame)
            if appearance.frostedFrame, let light {
                rim.fill(light).opacity(0.68)
                rim.inset(by: side * 0.014).stroke(.white.opacity(0.16), lineWidth: side * 0.023)
            }
            rim.stroke(.white.opacity(white || appearance.frostedFrame ? 0.68 : 0.26), lineWidth: 1)
            let inner = RoundedRectangle(cornerRadius: side * 0.085, style: .continuous)
            inner.fill(LinearGradient(colors: [Color(white: white ? 0.94 : 0.16), Color(white: white ? 0.74 : 0.065)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(inner.stroke(Color(white: white ? 0.99 : 0.42), lineWidth: 2))
                .overlay(inner.inset(by: 3).stroke(.black.opacity(white ? 0.23 : 0.75), lineWidth: 2))
                .overlay {
                    if let light {
                        halo(inner, color: light, radius: side * 0.032)
                        inner.stroke(light, lineWidth: max(1.5, side * 0.005))
                        inner.stroke(.white.opacity(0.29), lineWidth: 0.8)
                    }
                }
                .padding(side * 0.062)
            ForEach(0..<4, id: \.self) { i in
                Circle().fill(Color(white: 0.08))
                    .overlay(Circle().stroke(.gray.opacity(0.6), lineWidth: 1))
                    .overlay(Capsule().fill(.gray.opacity(0.4)).frame(height: 1).padding(2).rotationEffect(.degrees(45)))
                    .frame(width: side * 0.027)
                    .offset(x: side * (i.isMultiple(of: 2) ? -0.39 : 0.39), y: side * (i < 2 ? -0.39 : 0.39))
            }
            VStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in
                    Capsule().fill(Color(white: 0.36))
                        .frame(width: side * 0.016, height: 3)
                }
            }.offset(x: -side * 0.397, y: side * 0.237)
            Text("BECKON").font(.system(size: side * 0.024, weight: .semibold, design: .rounded))
                .tracking(2.4).foregroundStyle((white ? Color.black : .white).opacity(0.62)).offset(y: side * 0.397)
        }
        .accessibilityHidden(true)
    }

    // A stepped falloff preserves the hue around the entire diffuser, even
    // when the gradient is multicoloured or macOS renders it offscreen.
    private func halo(_ outline: RoundedRectangle, color: AngularGradient, radius: CGFloat) -> some View {
        Canvas { context, size in
            let path = outline.path(in: CGRect(origin: .zero, size: size).insetBy(dx: radius, dy: radius))
            for step in 1...12 {
                let progress = Double(step) / 12
                context.opacity = 0.18 * (1 - progress) * (1 - progress)
                context.stroke(path, with: .style(color), lineWidth: 2 * radius * progress)
            }
        }
        .padding(-radius)
    }
}
