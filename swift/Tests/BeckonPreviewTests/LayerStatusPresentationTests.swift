import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class LayerStatusPresentationTests: XCTestCase, OffscreenControls {
    func testLightingOnlyDoesNotAnnouncePausedLinks() async throws {
        try await scenario(glow: true, expected: ["Confirm layer order for Bluetooth lighting"],
                           absent: ["App linking paused"])
    }

    func testPausedLinkingStillNamesEnabledKeys() async throws {
        try await scenario(follow: true, keys: true,
                           expected: ["1 binding on this layer", "App linking paused", "Confirm layer order"])
    }

    func testLinkingAndLightingAskForTheSameLayerCheckOnlyOnce() async throws {
        let fixture = try await makeFixture(follow: true, glow: true, keys: true)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        func verify(_ prompt: String, file: StaticString = #filePath, line: UInt = #line) {
            let status = PreviewStatus(monitor: monitor, bindings: monitor.bindings)
            let menu = status.menuDetails.compactMap { $0 }.joined(separator: " ")
            for message in [menu, status.footer(hint: "")] {
                XCTAssertTrue(message.contains("App linking paused"), file: file, line: line)
                XCTAssertTrue(message.contains("Bluetooth lighting paused"), file: file, line: line)
                XCTAssertEqual(message.components(separatedBy: prompt).count - 1, 1, message, file: file, line: line)
            }
        }
        verify("Confirm layer order")
        monitor.receive(.preferencesChanged(try XCTUnwrap(monitor.settingsRevision)))
        verify("Review the saved layout")
    }

    func testPositiveControlOnlyKeys() async throws {
        try await scenario(keys: true, expected: ["1 binding on this layer"],
                           absent: ["App linking paused", "Confirm layer order"])
    }

    func testViewingAnotherLayerKeepsActionsRunningUntilTheLayoutIsStale() async throws {
        let fixture = try await makeFixture(follow: true, glow: true, keys: true)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = makeWindow(monitor)
        defer { window.close() }
        let delegate = PreviewDelegate(monitor: monitor)

        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        try await window.settle()
        assertStatus(["1 binding on this layer", "Following linked apps", "Bluetooth lighting · 25% limit"],
                     window: window.host, menu: delegate.serviceMenu)

        try await press("2 · Editing", .button, in: window)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertTrue(monitor.bindings.enabled)
        XCTAssertFalse(monitor.browsing)
        XCTAssertEqual(monitor.session.active, PreviewFixture.first)
        try window.captureFixture("View-other-layer")
        try await press("1 · Home", .button, in: window)
        monitor.receive(.preferencesChanged(try XCTUnwrap(monitor.settingsRevision)))
        try await window.settle()
        assertStatus(["Bindings paused", "App linking paused", "Bluetooth lighting paused", "Review the saved layout"],
                     window: window.host, menu: delegate.serviceMenu)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testHeldKeyBlocksOrderReviewInWindowMenuAndLightingSettings() async throws {
        let fixture = try await makeFixture(follow: false, glow: true, keys: false)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = makeWindow(monitor)
        defer { window.close() }
        let delegate = PreviewDelegate(monitor: monitor)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 10, .ready, true))
        XCTAssertNil(monitor.mappingReview)
        try await window.settle()
        assertStatus(["Bluetooth lighting paused", "Release all keys to review the layer order."],
                     absent: ["App linking paused", "Confirm layer order"],
                     window: window.host, menu: delegate.serviceMenu)
        XCTAssertFalse(buttonNames(in: window.host).contains("Review layer order…"))

        let settings = OffscreenWindow(PadGlowSettings(
            monitor: monitor, preferences: .constant(monitor.preferences), pendingReview: .constant(nil),
            editable: true, reviewOrder: {}, revert: .init(enabled: false, action: {})
        ).environment(\.accessibilityEnabled, true), size: .init(width: 680, height: 500), style: .titled)
        defer { settings.close() }
        try await settings.settle()
        XCTAssertTrue(staticText(in: settings.host).contains { $0.contains("Release all keys to review the layer order.") })
        XCTAssertFalse(buttonNames(in: settings.host).contains { $0.hasPrefix("Review layer order") })

        monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 60, .ready, false))
        XCTAssertNotNil(monitor.mappingReview)
        try await window.settle()
        assertStatus(["Confirm layer order for Bluetooth lighting"], absent: ["Release all keys"],
                     window: window.host, menu: delegate.serviceMenu)
        XCTAssertTrue(buttonNames(in: window.host).contains("Review layer order…"))
        XCTAssertTrue(buttonNames(in: settings.host).contains("Review layer order…"))
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testBrowsingAnotherProfileRequiresLiveBeforeReviewInWindowMenuAndSettings() async throws {
        let fixture = try await makeFixture(follow: true, glow: false, keys: false)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = makeWindow(monitor)
        defer { window.close() }
        let delegate = PreviewDelegate(monitor: monitor)
        monitor.browse(.init(profile: 1, layer: 1))
        XCTAssertNil(monitor.mappingReview)
        try await window.settle()
        let guidance = "Return to the pad to review the active profile’s layer order."
        assertStatus(["App linking paused", guidance], absent: ["Confirm layer order"],
                     window: window.host, menu: delegate.serviceMenu)
        XCTAssertFalse(buttonNames(in: window.host).contains("Review layer order…"))

        let settings = OffscreenWindow(AppLinkingSettings(
            monitor: monitor, preferences: .constant(monitor.preferences), pendingReview: .constant(nil),
            canEditPreferences: true, revert: .init(enabled: false, action: {})
        ).environment(\.accessibilityEnabled, true), size: .init(width: 680, height: 500), style: .titled)
        defer { settings.close() }
        try await settings.settle()
        XCTAssertTrue(staticText(in: settings.host).contains { $0.contains(guidance) })

        try await press("Return to pad", .button, in: window)
        XCTAssertNotNil(monitor.mappingReview)
        assertStatus(["App linking paused", "Confirm layer order"], absent: [guidance],
                     window: window.host, menu: delegate.serviceMenu)
        XCTAssertTrue(buttonNames(in: window.host).contains("Review layer order…"))
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testSelectedActionReportsForegroundReadback() async throws {
        let rex = PreviewRex()
        let fixture = try await makeFixture(follow: false, glow: false, keys: true, rex: rex)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = makeWindow(monitor)
        defer { window.close() }
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 10, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 60, .ready, false))
        await monitor.bindings.job?.value
        XCTAssertEqual(rex.focused, [rex.destinations[0]])
        try await window.settle()
        let texts = staticText(in: window.host)
        let reported = "Selected \(rex.destinations[0].title) · App in foreground"
        XCTAssertTrue(texts.contains { $0.contains(reported) }, "Missing '\(reported)' in \(texts)")
    }

    private func scenario(follow: Bool = false, glow: Bool = false, keys: Bool = false,
                          expected: [String], absent: [String] = []) async throws {
        let rex = PreviewRex()
        let fixture = try await makeFixture(follow: follow, glow: glow, keys: keys, rex: rex)
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = makeWindow(monitor)
        defer { window.close() }
        let delegate = PreviewDelegate(monitor: monitor)
        try await window.settle()
        XCTAssertEqual(window.host.bounds.width, 778)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertEqual(monitor.bindings.enabled, keys)
        assertStatus(expected, absent: absent, window: window.host, menu: delegate.serviceMenu)
        let visibleMenu = delegate.serviceMenu.items.filter { !$0.isHidden }.map(\.title)
        XCTAssertEqual(visibleMenu.contains("Pause bindings"), keys)
        let buttons = buttonNames(in: window.host)
        XCTAssertEqual(buttons.contains("Pause bindings"), keys)
        XCTAssertEqual(buttons.contains("Review layer order…"), follow || glow)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertTrue(rex.focused.isEmpty)
    }

    private func makeFixture(follow: Bool, glow: Bool, keys: Bool,
                             rex: PreviewRex = PreviewRex()) async throws -> PreviewFixture {
        let fixture = try PreviewFixture(rex: rex)
        var preferences = PadPreferences.initial
        if glow { preferences.setGlow(.dim, for: .bluetooth, layout: fixture.layout) }
        if follow { preferences.setFollowing(true, layout: fixture.layout) }
        if keys {
            XCTAssertTrue(preferences.bind(rex.destinations[0].reference, to: .init(position: PreviewFixture.first, number: 1),
                                           in: fixture.layout))
        }
        _ = try fixture.store.save(preferences, replacing: fixture.store.load())
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        if keys {
            let review = try await monitor.prepareBindings()
            let allowed = await monitor.enableBindings(review)
            XCTAssertTrue(allowed)
        }
        return fixture
    }

    private func makeWindow(_ monitor: PadMonitor) -> OffscreenWindow<some View> {
        OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                        size: .init(width: 778, height: 576), style: .titled)
    }

    private func nodes(in view: NSView, role: NSAccessibility.Role) -> [AnyObject] {
        func collect(_ node: AnyObject, depth: Int) -> [AnyObject] {
            if node.accessibilityRole?() == role { return [node] }
            guard depth < 7 else { return [] }
            return (node.accessibilityChildren?() ?? []).flatMap { collect($0 as AnyObject, depth: depth + 1) }
        }
        return collect(view, depth: 0)
    }

    private func buttonNames(in view: NSView) -> [String] {
        (nodes(in: view, role: .button) + nodes(in: view, role: .link)).compactMap { $0.accessibilityLabel?() }
    }

    private func staticText(in view: NSView) -> [String] {
        nodes(in: view, role: .staticText).flatMap { node in
            let value: String? = node.accessibilityValue?()
            return [node.accessibilityLabel?(), value].compactMap { $0 }
        }
    }

    private func assertStatus(_ expected: [String], absent: [String] = [], window: NSView, menu: NSMenu,
                              file: StaticString = #filePath, line: UInt = #line) {
        let labels = staticText(in: window)
        let titles = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
        for text in expected {
            XCTAssertTrue(labels.contains { $0.contains(text) }, "Missing '\(text)' in window: \(labels)", file: file, line: line)
            XCTAssertTrue(titles.contains { $0.contains(text) }, "Missing '\(text)' in menu: \(titles)", file: file, line: line)
        }
        for text in absent {
            XCTAssertFalse(labels.contains { $0.contains(text) }, "Unexpected '\(text)' in window: \(labels)", file: file, line: line)
            XCTAssertFalse(titles.contains { $0.contains(text) }, "Unexpected '\(text)' in menu: \(titles)", file: file, line: line)
        }
    }
}
