import AppKit
import BeckonActions
import SwiftUI

struct ShortcutRecorder: NSViewRepresentable {
    let app: ActionReference?
    let hasRecording: Bool
    let start: () -> Void
    let chord: (UInt16, NSEvent.ModifierFlags) -> Bool
    let cancel: () -> Void
    let unavailable: () -> Void
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> ShortcutCaptureControl {
        ShortcutCaptureControl(frame: .zero)
    }

    func updateNSView(_ view: ShortcutCaptureControl, context: Context) {
        view.onStart = start
        view.onChord = chord
        view.onCancel = cancel
        view.onUnavailable = unavailable
        view.configure(app: enabled ? app : nil, hasRecording: hasRecording)
    }
}

/// Capture only in this window after the user explicitly arms the focused
/// button. A view-local key equivalent also keeps Command shortcuts away
/// from Beckon's menu while recording.
final class ShortcutCaptureControl: NSButton {
    var onStart: (() -> Void)?
    var onChord: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
    var onCancel: (() -> Void)?
    var onUnavailable: (() -> Void)?
    private var app: ActionReference?
    private var hasRecording = false
    private(set) var isRecording = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        target = self
        action = #selector(arm)
        updateLabel()
    }

    required init?(coder: NSCoder) { return nil }

    func configure(app: ActionReference?, hasRecording: Bool) {
        if self.app != app { finish(cancelled: false) }
        self.app = app
        self.hasRecording = hasRecording
        isEnabled = app != nil
        updateLabel()
    }

    @objc private func arm() {
        guard isEnabled, !isRecording, let window else { return }
        guard window.makeFirstResponder(self), window.firstResponder === self else {
            onUnavailable?()
            return
        }
        isRecording = true
        updateLabel()
        onStart?()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, window !== newWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            finish(cancelled: false)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func windowLostFocus() { finish(cancelled: true) }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        finish(cancelled: true)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !consume(event) { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        consume(event) || super.performKeyEquivalent(with: event)
    }

    private func consume(_ event: NSEvent) -> Bool {
        guard isRecording, isEnabled, event.type == .keyDown, let window,
              window.firstResponder === self, event.windowNumber == window.windowNumber else { return false }
        if event.isARepeat { return true }
        let navigationModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 && navigationModifiers.isEmpty {
            finish(cancelled: true)
        } else if event.keyCode == 48 && navigationModifiers.subtracting(.shift).isEmpty {
            finish(cancelled: true)
            if navigationModifiers.contains(.shift) { window.selectPreviousKeyView(self) }
            else { window.selectNextKeyView(self) }
        } else if onChord?(event.keyCode, event.modifierFlags) == true {
            finish(cancelled: false)
        }
        return true
    }

    private func finish(cancelled: Bool) {
        guard isRecording else { return }
        isRecording = false
        updateLabel()
        if cancelled { onCancel?() }
    }

    private func updateLabel() {
        title = isRecording ? "Recording shortcut…" : hasRecording ? "Record Again" : "Record Shortcut"
        setAccessibilityLabel(title)
    }
}
