import SwiftUI

/// An opaque cap hides the switch light except around its edges. Frosted
/// plastic diffuses the same light behind the top surface and its legend.
struct KeycapSurface: View {
    let finish: CapFinish
    let side: CGFloat
    let press: Color?

    private var bevel: [Color] {
        switch finish {
        case .black: [Color(white: 0.34), Color(white: 0.17)]
        case .white: [.white, Color(white: 0.86)]
        case .frosted: [.white.opacity(0.70), Color(red: 0.81, green: 0.88, blue: 1).opacity(0.52)]
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.21, style: .continuous)
        if let press, finish == .frosted {
            shape.fill(press)
                .overlay {
                    shape.fill(LinearGradient(colors: [.white.opacity(0.30), .clear, .black.opacity(0.14)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
                    Capsule().fill(press)
                        .overlay(Capsule().stroke(.white.opacity(0.21), lineWidth: 0.8))
                        .padding(side * 0.085)
                }
                .overlay(shape.stroke(.white.opacity(0.32), lineWidth: 1))
                .shadow(color: press.opacity(0.6), radius: side * 0.08)
        } else {
            shape.fill(LinearGradient(colors: bevel, startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(shape.stroke(.white.opacity(finish == .black ? 0.13 : 0.56)))
                .overlay {
                    Capsule()
                        .fill(LinearGradient(colors: [.black.opacity(0.16), .white.opacity(0.06)],
                                             startPoint: .topTrailing, endPoint: .bottomLeading))
                        .overlay(Capsule().stroke(.white.opacity(0.07), lineWidth: 0.7))
                        .padding(side * 0.085)
                }
                .overlay {
                    if let press {
                        shape.strokeBorder(press, lineWidth: max(2, side * 0.055))
                            .shadow(color: press, radius: side * 0.05)
                    }
                }
        }
    }
}
