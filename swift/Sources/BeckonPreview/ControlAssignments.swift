import SwiftUI
import CreatorMicroMonitor

extension PadBinding {
    var controlName: String {
        switch code {
        case "KC_NONE", "KC_NO": return "Unassigned"
        case "KC_UP": return "Up arrow"
        case "KC_DOWN": return "Down arrow"
        case "KC_LEFT": return "Left arrow"
        case "KC_RIGHT": return "Right arrow"
        case "KC_ENT", "KC_ENTER": return "Return"
        case "KC_ESC": return "Escape"
        case "KC_BSPC": return "Delete"
        case "KC_DEL": return "Forward delete"
        case "KC_VOLU": return "Volume up"
        case "KC_VOLD": return "Volume down"
        case "KC_MUTE": return "Mute"
        case "KC_TAB": return "Tab"
        case "KC_SPC", "KC_SPACE": return "Space"
        case "KC_PGUP": return "Page Up"
        case "KC_PGDN": return "Page Down"
        case "KI_CS_TOGGLE": return "Toggle Cheat-Sheet"
        case "KI_X": return "Close"
        default:
            if name == code, code.hasPrefix("KC_") {
                let value = String(code.dropFirst(3))
                if value.count == 1 || (value.first == "F" && Int(value.dropFirst()) != nil) { return value }
                return "Keyboard shortcut"
            }
            return name
        }
    }
}

/// Show the saved source, including gaps and vendor controls. These rows don't execute actions.
struct ControlAssignments: View {
    let control: Control
    let layer: PadLayer?
    @Binding var selectedSector: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let layer {
                if control == .dial {
                    encoder(layer)
                } else {
                    joystick(layer)
                }
            } else {
                Text("Connect the pad to see its saved assignments.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func encoder(_ layer: PadLayer) -> some View {
        let entries = layer.encoderBindings.first ?? []
        if entries.isEmpty {
            Text("No saved encoder assignments")
        } else {
            ForEach(entries.indices, id: \.self) { index in
                let turns = ["Left", "Right", "Click"]
                assignment(turns.indices.contains(index) ? turns[index] : "Input \(index + 1)", entries[index])
            }
        }
    }

    @ViewBuilder private func joystick(_ layer: PadLayer) -> some View {
        let entries = layer.sectors
        if entries.isEmpty {
            if layer.stick != "Vendor" { Text(layer.stick) }
            Text("No radial menu saved on this layer.")
                .foregroundStyle(.secondary).font(.callout)
        } else {
            HStack {
                Text("Radial menu").font(.headline)
                Spacer()
                Text("\(entries.count) sectors").foregroundStyle(.secondary)
            }
            if entries.allSatisfy({ $0.arc != nil }) {
                HStack(spacing: 16) {
                    SectorWheel(sectors: entries, selected: $selectedSector)
                        .frame(width: 128, height: 128)
                    if entries.indices.contains(selectedSector) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Sector \(selectedSector + 1)").font(.caption).foregroundStyle(.secondary)
                            Text(entries[selectedSector].binding?.controlName ?? "Unknown assignment")
                                .fontWeight(.medium).lineLimit(4)
                        }
                        .accessibilityHidden(true)
                    }
                }
            }
            ForEach(entries.indices, id: \.self) { index in
                let sector = entries[index]
                Button { selectedSector = index } label: {
                    HStack(spacing: 8) {
                        Text("\(index + 1)").font(.callout.weight(.semibold).monospacedDigit())
                            .frame(width: 23, height: 23)
                            .foregroundStyle(selectedSector == index ? Color.white : .primary)
                            .background(selectedSector == index ? Color.accentColor : Color.primary.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: 6))
                        if let angle = sector.arc?.center {
                            Image(systemName: "arrow.right").rotationEffect(.degrees(angle * 360))
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        Text(sector.binding?.controlName ?? "Unknown assignment").lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.accessibleSectorEntry(sector, index: index))
                .accessibilityAddTraits(selectedSector == index ? .isSelected : [])
                .help(sector.binding?.code ?? "No readable key code")
            }
        }
    }

    static func accessibleSectorEntry(_ sector: JoystickSector, index: Int) -> String {
        let title = "Sector \(index + 1)"
        let name = sector.binding?.controlName ?? "Unknown assignment"
        guard let center = sector.arc?.center else { return "\(title), direction unavailable, \(name)" }
        let degrees = Int((center * 360).rounded()) % 360
        return "\(title), \(degrees) degrees clockwise from the right, \(name)"
    }

    private func assignment(_ title: String, _ entry: PadBinding) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
            Text(entry.controlName).fontWeight(.medium).lineLimit(2)
            Spacer(minLength: 0)
        }
        .help(entry.code)
        .accessibilityElement(children: .combine)
    }
}

private struct SectorWheel: View {
    let sectors: [JoystickSector]
    @Binding var selected: Int

    var body: some View {
        ZStack {
            ForEach(sectors.indices, id: \.self) { index in
                if let arc = sectors[index].arc {
                    let shape = Wedge(arc: arc)
                    shape.fill(selected == index ? Color.accentColor : Color.primary.opacity(0.09))
                        .contentShape(shape)
                        .onTapGesture { selected = index }
                        .overlay {
                            if arc.extent >= 0.075 {
                                let angle = 2 * .pi * arc.center
                                Text("\(index + 1)").font(.caption.weight(.semibold))
                                    .foregroundStyle(selected == index ? Color.white : .primary)
                                    .offset(x: cos(angle) * 43, y: sin(angle) * 43)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .foregroundStyle(.secondary)
        }
        .accessibilityHidden(true) // The labelled buttons below provide the same selection.
    }

    private struct Wedge: Shape {
        let arc: JoystickSector.Arc
        func path(in rect: CGRect) -> Path {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = min(rect.width, rect.height) / 2
            let gap = min(1.6, arc.extent * 30)
            let a = Angle.degrees(arc.start * 360 + gap)
            let b = Angle.degrees((arc.start + arc.extent) * 360 - gap)
            var p = Path()
            p.addArc(center: center, radius: radius, startAngle: a, endAngle: b, clockwise: false)
            p.addArc(center: center, radius: radius * 0.38, startAngle: b, endAngle: a, clockwise: true)
            p.closeSubpath()
            return p
        }
    }
}
