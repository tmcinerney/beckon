import SwiftUI

struct DeviceAppearanceControls: View {
    @Binding var appearance: PadAppearance

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("Appearance", systemImage: "paintpalette").font(.headline)
                Spacer()
                Text("Preview only").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("Shell").frame(width: 76, alignment: .leading)
                FinishChoice(finish: .black, item: "shell", selected: appearance.shell == .black) {
                    appearance.shell = .black
                }
                FinishChoice(finish: .white, item: "shell", selected: appearance.shell == .white) {
                    appearance.shell = .white
                }
            }
            HStack {
                Toggle("Frosted frame", isOn: $appearance.frostedFrame)
                    .toggleStyle(.checkbox)
                    .accessibilityHint("Show the translucent frame for Creator Micro 2 Pro.")
                Spacer()
                Text("Creator Micro 2 Pro").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Default keycaps")
                Picker("Default keycaps", selection: $appearance.defaultFinish) {
                    Text("Mixed").tag(CapFinish?.none)
                    ForEach(CapFinish.allCases, id: \.self) { finish in
                        Text(finish.title).tag(Optional(finish))
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
                Text("Select a key on the pad to give it a different finish.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct KeycapFinishControl: View {
    @Binding var appearance: PadAppearance
    let position: CapPosition

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Keycap finish").font(.headline)
                Spacer()
                if appearance.customized(position) {
                    Button("Use default") { appearance.set(nil, for: position) }
                        .buttonStyle(.link).controlSize(.small)
                        .help("Restore the default \(appearance.base(for: position).rawValue) keycap.")
                }
            }
            HStack(spacing: 6) {
                ForEach(CapFinish.allCases, id: \.self) { finish in
                    FinishChoice(finish: finish, item: "keycap", selected: appearance.finish(for: position) == finish) {
                        appearance.set(finish, for: position)
                    }
                }
            }
            Text("Preview only · All layers").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct FinishChoice: View {
    let finish: CapFinish
    let item: String
    let selected: Bool
    let action: () -> Void

    private var swatch: [Color] {
        switch finish {
        case .black: [Color(white: 0.30), Color(white: 0.08)]
        case .white: [.white, Color(white: 0.84)]
        case .frosted: [.white, Color(red: 0.54, green: 0.79, blue: 0.98), Color(red: 0.79, green: 0.64, blue: 0.94)]
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(LinearGradient(colors: swatch, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.primary.opacity(0.21)))
                    .frame(width: 16, height: 16)
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(finish == .black ? Color.white : .black)
                        }
                    }
                Text(finish.title).font(.callout.weight(selected ? .semibold : .regular)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 29)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.055),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor, lineWidth: 1.5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(finish.title) \(item)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
