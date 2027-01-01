import AppActivation
import AppKit
import BeckonActions
import SwiftUI

struct RunningAppOption: Equatable, Identifiable {
    let id: ActionReference
    let name: String
    let detail: String

    var label: String { detail.isEmpty ? name : "\(name) · \(detail)" }

    @MainActor static func available(in apps: [ActionChoice]) -> [Self] {
        let provider = FocusAppActions()
        let counts = Dictionary(grouping: apps, by: \.id)
        return apps.compactMap { app in
            guard counts[app.id]?.count == 1, app.disabledReason == nil,
                  let name = provider.title(for: app.id) else { return nil }
            return Self(id: app.id, name: name, detail: app.detail)
        }
    }
}

/// NSPopUpButton.addItem(withTitle:) removes existing items with the same title.
/// Retain the original option even when two applications have the same name.
struct AppPicker<Value: Equatable>: NSViewRepresentable {
    struct Choice: Equatable {
        let title: String
        let value: Value

        init(_ title: String, _ value: Value) {
            self.title = title
            self.value = value
        }
    }

    let label: String
    let choices: [Choice]
    @Binding var selection: Value
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.cell?.lineBreakMode = .byTruncatingMiddle
        button.target = context.coordinator
        button.action = #selector(Coordinator.pick(_:))
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        button.setAccessibilityLabel(label)
        coordinator.choose = { selection = $0 }
        if coordinator.choices != choices {
            coordinator.choices = choices
            button.removeAllItems()
            for option in choices {
                button.menu?.addItem(withTitle: option.title, action: nil, keyEquivalent: "")
            }
        }
        button.isEnabled = enabled && !choices.isEmpty
        let index = choices.firstIndex { $0.value == selection } ?? -1
        if button.indexOfSelectedItem != index { button.selectItem(at: index) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject {
        var choices: [Choice] = []
        var choose: ((Value) -> Void)?

        @objc func pick(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard choices.indices.contains(index) else { return }
            choose?(choices[index].value)
        }
    }
}
