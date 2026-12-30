import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class KeyIndicatorPresentationTests: XCTestCase, OffscreenControls {
    func testAgentInspectorExplainsWhenPadLightsOnlyFollowPresses() async throws {
        for mode in [KeyLightingMode.presses, .agents] {
            let fixture = try await DailySetupFixture()
            defer { fixture.remove() }
            let monitor = fixture.monitor
            var draft = monitor.preferences
            draft.setKeyLighting(mode, for: .bluetooth, layout: fixture.layout)
            let saved = await monitor.savePreferences(draft, revision: monitor.settingsRevision)
            XCTAssertTrue(saved)
            let review = try await monitor.prepareBindings()
            let enabled = await monitor.enableBindings(review, includeLayerSettings: true)
            XCTAssertTrue(enabled)
            let visible = PreviewVisibility()
            visible.visible = true
            let screen = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(1), visibility: visible)
                .environment(\.accessibilityEnabled, true), size: .init(width: 916, height: 642))
            defer { screen.close() }
            try await screen.settle()
            // The first Bluetooth report can still be settling when the
            // inspector renders. Wait for both the observed status and output.
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                let ready = text(in: screen.host).contains { $0.contains("Done · Focused in session") }
                if ready && (mode == .presses || fixture.base.feed.lights.count >= 2) { break }
                try await screen.settle()
            }
            let labels = text(in: screen.host)
            XCTAssertTrue(labels.contains { $0.contains("Done · Focused in session") })
            XCTAssertEqual(labels.contains("Status on screen only"), mode == .presses)
            XCTAssertEqual(labels.contains("Set up agent lights on Bluetooth"), mode == .presses)
            XCTAssertEqual(fixture.base.feed.lights.count, mode == .presses ? 0 : 2)
            XCTAssertTrue(fixture.rex.focused.isEmpty)
            try screen.captureFixture(mode == .presses ? "Agent-presses" : "Agent-status")
            if mode == .presses {
                try await press("Set up agent lights on Bluetooth", .link, in: screen)
                XCTAssertTrue(monitor.editing)
                XCTAssertFalse(monitor.bindings.enabled)
                XCTAssertEqual(monitor.preferences, draft)
                monitor.setEditing(false)
            }
        }
    }

    func testAgentRimsUseTheObservedColourAndLeaveMicAndTrialAlone() throws {
        let saved = try DailySetupFixture.makeLayout()[DailySetupFixture.layer]?.lighting
        let lights = DisplayLighting(saved: saved)
        let active = KeyIndicator.agent(.init(phase: .done, focused: true))
        let other = KeyIndicator.agent(.init(phase: .done, focused: false))
        let unknown = KeyIndicator.agent(.init(phase: .unknown, focused: true))
        let bright = try XCTUnwrap(lights.pattern(selected: false, indicator: active, showAgentLights: true))
        let dim = try XCTUnwrap(lights.pattern(selected: true, indicator: other, showAgentLights: true))
        XCTAssertEqual(bright.rgb, KeyIndicator.focusColor)
        XCTAssertEqual(dim.rgb, 0x20c873)
        XCTAssertGreaterThan(bright.brightness, dim.brightness)
        XCTAssertEqual(lights.pattern(selected: true, indicator: unknown, showAgentLights: true), lights.selectedKey)
        XCTAssertNil(lights.pattern(selected: true, indicator: .shortcut, showAgentLights: true))
        let trial = DisplayLighting(saved: saved, trial: .init(zone: .key, choice: .off))
        XCTAssertNil(trial.pattern(selected: true, indicator: active, showAgentLights: false))
        XCTAssertNotNil(DisplayLighting(saved: nil).pattern(selected: false, indicator: active, showAgentLights: true))
    }

    func testHeldMergedShortcutRendersSolidRedEvenWhenPressedAndFlashing() throws {
        let pair = try XCTUnwrap(KeyPair(11, 12))
        func render(_ indicator: KeyIndicator?) throws -> NSBitmapImageRep {
            let cap = Keycap(control: .key(11), pair: pair, legends: [KeyLegend("", "mic.fill")],
                             pressed: true, flashed: true, selected: false, focused: false,
                             reduceMotion: true, indicator: indicator, finish: .frosted)
            let renderer = ImageRenderer(content: cap.frame(width: 116, height: 56))
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        let held = try render(.shortcut)
        let pressed = try render(nil)
        // Compare against an identically rendered reference so display color
        // management does not turn a flat surface into a channel assertion.
        let reference = ImageRenderer(content: Color(red: 1, green: 0, blue: 0)
            .frame(width: 116, height: 56).compositingGroup())
        let redSample = NSBitmapImageRep(cgImage: try XCTUnwrap(reference.cgImage))
        let expected = try XCTUnwrap(redSample.colorAt(x: 14, y: 14)?.usingColorSpace(.sRGB))
        for point in [(14, 14), (100, 40)] {
            let red = try XCTUnwrap(held.colorAt(x: point.0, y: point.1)?.usingColorSpace(.sRGB))
            XCTAssertEqual(red.redComponent, expected.redComponent, accuracy: 0.02)
            XCTAssertEqual(red.greenComponent, expected.greenComponent, accuracy: 0.02)
            XCTAssertEqual(red.blueComponent, expected.blueComponent, accuracy: 0.02)
            let green = try XCTUnwrap(pressed.colorAt(x: point.0, y: point.1)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(green.greenComponent, green.redComponent + 0.2)
        }
    }

    func testAgentFocusBadgeIsSeparateFromInspectorAndKeyboardSelection() throws {
        func render(agentFocused: Bool, pressed: Bool = false) throws -> NSBitmapImageRep {
            let activity = ActionActivity(phase: .running, focused: agentFocused)
            let cap = Keycap(control: .key(1), pair: nil, legends: [KeyLegend("Search", "magnifyingglass")],
                             pressed: pressed, flashed: false, selected: true, focused: true,
                             reduceMotion: true, indicator: .agent(activity), finish: .frosted)
            let renderer = ImageRenderer(content: cap.frame(width: 64, height: 64))
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        func violetPixels(_ image: NSBitmapImageRep) -> Int {
            var count = 0
            for y in 4..<(image.pixelsHigh - 4) {
                for x in 4..<(image.pixelsWide - 4) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       color.redComponent > color.greenComponent + 0.13,
                       color.blueComponent > color.redComponent + 0.18 { count += 1 }
                }
            }
            return count
        }
        XCTAssertEqual(violetPixels(try render(agentFocused: false)), 0)
        XCTAssertGreaterThan(violetPixels(try render(agentFocused: true)), 25)
        XCTAssertEqual(violetPixels(try render(agentFocused: true, pressed: true)), 0)
    }

    func testLiveKeypadKeepsOneMergedCapAndSpeaksSessionStatusSeparatelyFromSelection() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.receive(.activity(1, .edge(route: "SA_2", down: true), 20, .ready, true))
        let position = PreviewFixture.first
        let controls = ControlLayoutPresentation(layer: fixture.layout[position], caps: monitor.preferences.caps)
        let agent = PhysicalKey(position: position, number: 1)
        let merged = PhysicalKey(position: position, number: 11)
        let keypad = KeypadView(session: monitor.session, position: position, selection: .constant(.key(2)),
                                controls: controls, indicators: [
                                    agent: .agent(.init(phase: .waiting, focused: true)),
                                    merged: .shortcut
                                ])
        let window = OffscreenWindow(keypad.environment(\.accessibilityEnabled, true),
                                     size: .init(width: 400, height: 400), style: .titled)
        defer { window.close() }
        try await window.settle()

        let buttons = (window.host.accessibilityChildren() ?? []).map { $0 as AnyObject }
            .filter { $0.accessibilityRole?() == .button }
        let agentButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel?() == "Key 1" })
        let agentValue: String? = agentButton.accessibilityValue?()
        XCTAssertEqual(agentValue, "Search, Needs attention · Focused in session")
        XCTAssertEqual(agentButton.isAccessibilitySelected?(), false)
        let inspected = try XCTUnwrap(buttons.first { $0.accessibilityLabel?() == "Key 2" })
        XCTAssertEqual(inspected.isAccessibilitySelected?(), true)
        let shortcut = buttons.filter { $0.accessibilityLabel?() == "Keys 11 and 12" }
        XCTAssertEqual(shortcut.count, 1)
        XCTAssertFalse(buttons.contains { ["Key 11", "Key 12"].contains($0.accessibilityLabel?() ?? "") })
        let shortcutValue: String? = try XCTUnwrap(shortcut.first).accessibilityValue?()
        XCTAssertEqual(shortcutValue, "Talk left · Talk right, Pressed, Shortcut held")
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testLayoutPreviewSuppressesLiveIndicators() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.connect(1)
        let position = PreviewFixture.first
        let controls = ControlLayoutPresentation(layer: fixture.layout[position], caps: [])
        let preview = KeypadView(session: fixture.monitor.session, position: position, selection: .constant(.key(1)),
                                 controls: controls, layoutOnly: true, indicators: [
                                     .init(position: position, number: 1): .agent(.init(phase: .done, focused: true))
                                 ])
        let window = OffscreenWindow(preview.environment(\.accessibilityEnabled, true),
                                     size: .init(width: 400, height: 400), style: .titled)
        defer { window.close() }
        try await window.settle()

        let key = try XCTUnwrap((window.host.accessibilityChildren() ?? []).map { $0 as AnyObject }.first {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == "Key 1"
        })
        let value: String? = key.accessibilityValue?()
        XCTAssertEqual(value, "Search")
    }
}
