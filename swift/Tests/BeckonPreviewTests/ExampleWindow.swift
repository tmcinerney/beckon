import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

extension OffscreenControls where Self: XCTestCase {
    /// The website shows two example pads. A real pad keeps its chosen finish
    /// when the system appearance changes. Keep both overrides in these fixtures.
    func exampleWindow(_ monitor: PadMonitor, selection: PadControl = .key(1),
                       visibility: PreviewVisibility = PreviewVisibility(), defaults: UserDefaults? = nil,
                       size: NSSize, style: NSWindow.StyleMask = .borderless) -> OffscreenWindow<some View> {
        let domain = "test.beckon.example.\(UUID().uuidString)"
        let storage = defaults ?? UserDefaults(suiteName: domain)!
        if defaults == nil {
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: domain) }
        }
        let theme = ProcessInfo.processInfo.environment["BECKON_FIXTURE_THEME"]
        if theme == "light" {
            var pad = PadAppearance()
            pad.shell = .white
            pad.defaultFinish = .white
            AppearancePreferences(defaults: storage).value = pad
        }
        let content = PreviewWindow(monitor: monitor, selection: selection, visibility: visibility,
                                    appearanceDefaults: storage)
        let screen = OffscreenWindow(content.environment(\.accessibilityEnabled, true), size: size, style: style)
        if theme == "light" || theme == "dark" {
            screen.window.appearance = NSAppearance(named: theme == "light" ? .aqua : .darkAqua)
        }
        return screen
    }
}
