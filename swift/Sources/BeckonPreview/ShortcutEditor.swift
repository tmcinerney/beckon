import AppActivation
import AppKit
import BeckonActions
import SwiftUI

struct ShortcutEditorButton: View {
    let apps: [ActionChoice]
    let assign: (ActionChoice) -> Void
    @State private var presented = false
    @State private var presentation = UUID()

    var body: some View {
        Button {
            presentation = UUID()
            presented = true
        } label: {
            Label("Shortcut…", systemImage: "keyboard")
        }
        .help("Record an app shortcut or a global press and release.")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            ShortcutEditor(apps: apps, assign: assign) { presented = false }
                .id(presentation)
        }
    }
}

struct ShortcutEditor: View {
    let apps: [ActionChoice]
    let assign: (ActionChoice) -> Void
    let close: () -> Void
    @State private var global = false
    @State private var selected: ActionReference?
    @State private var reviewed: ActionChoice?
    @State private var recording = false
    @State private var problem: String?

    var body: some View {
        let options = RunningAppOption.available(in: apps)
        let app = options.first { $0.id == selected }
        let target = global ? HeldShortcutActions.recordingScope : app?.id
        let name = global ? "Global" : app?.name ?? ""
        VStack(alignment: .leading, spacing: 13) {
            Text("Keyboard shortcut").font(.headline)
            Picker("Send to", selection: $global) {
                Text("App shortcut").tag(false)
                Text("Global shortcut").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if global {
                Label("Press sends key down. Release sends key up.", systemImage: "hand.tap")
                    .font(.callout.weight(.medium))
            } else {
                HStack {
                    Text("Running app")
                    AppPicker(label: "Running app",
                              choices: [.init("Choose a running app", nil)] + options.map { .init($0.label, $0.id) },
                              selection: $selected)
                        .disabled(options.isEmpty)
                }
                if options.isEmpty {
                    Text("Open one copy of the app, then refresh actions in the key’s binding editor.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                ShortcutRecorder(app: target, hasRecording: reviewed != nil, start: {
                    reviewed = nil
                    problem = nil
                    recording = true
                }, chord: { keyCode, modifiers in
                    record(keyCode: keyCode, modifiers: modifiers, for: target)
                }, cancel: {
                    recording = false
                }, unavailable: {
                    problem = "Select Record Shortcut and try again."
                })
                .fixedSize()
                .disabled(target == nil)
                if let reviewed, target != nil {
                    Text("\(name) · \(reviewed.detail)")
                        .font(.callout.weight(.medium).monospacedDigit())
                        .accessibilityLabel("Recorded shortcut, \(reviewed.detail), for \(name)")
                }
            }
            if recording {
                Text("Press the shortcut now. Esc stops recording. macOS handles reserved shortcuts.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text("Use Command with a letter or number on a US keyboard layout. You can add Shift, Option or Control.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(global
                 ? "This goes to the entire Mac, even when the intended app is closed. Set the same shortcut in the receiving app."
                 : "After you enable this binding, the shortcut goes only to the reviewed copy of the app while it is in front.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Assign to Draft") {
                    guard let reviewed, let target, !recording,
                          global ? reviewed.id.action == HeldShortcutActions.actionID :
                            ShortcutActions.app(for: reviewed.id) == target else { return }
                    assign(reviewed)
                    close()
                }
                .disabled(reviewed == nil || target == nil || recording)
            }
        }
        .padding(18)
        .frame(width: 390, alignment: .leading)
        .onChange(of: target) { _ in
            recording = false
            reviewed = nil
            problem = nil
        }
    }

    private func record(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, for app: ActionReference?) -> Bool {
        guard recording, let app, app == (global ? HeldShortcutActions.recordingScope : selected) else { return false }
        do {
            reviewed = try global ? HeldShortcutActions.choice(keyCode: keyCode, modifiers: modifiers)
                : ShortcutActions.choice(for: app, keyCode: keyCode, modifiers: modifiers)
            problem = nil
            recording = false
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}
