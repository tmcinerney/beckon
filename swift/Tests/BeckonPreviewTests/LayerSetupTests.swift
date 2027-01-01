import AppKit
import AppActivation
import BeckonActions
import SwiftUI
import XCTest
@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
private struct WorkshopAgent: ActionProvider {
    static let actionID = ActionID(rawValue: "fixture.workshop")!

    var descriptor: ActionDescriptor {
        .init(id: Self.actionID, name: "Workshop", disclosure: "Use simulated threads.",
              emptyMessage: "No open threads.", role: .agent)
    }

    static func reference(_ index: Int) -> ActionReference {
        ActionReference(action: actionID, parameters: ["thread": String(index)])
    }

    func title(for target: ActionReference) -> String? {
        target.parameters["thread"].map { "Workshop thread \($0)" }
    }

    func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
        (0...8).map { index in
            let target = Self.reference(index)
            return AvailableAction(id: target, detail: "Simulated thread", state: "Ready", help: "For testing",
                                   disabledReason: index == 0 ? "Thread unavailable." : nil,
                                   displayTitle: title(for: target)) {
                XCTFail("Quick setup attempted a live action")
                return .completed
            }
        }
    }
}

@MainActor
final class LayerSetupTests: XCTestCase, OffscreenControls {
    private let position = DailySetupFixture.layer
    private let mic = DailySetupFixture.mic

    func testSuggestsOnlyFreeSignalsPreservesPinsAndRespectsTransportChoices() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let groups = try await fixture.choices()
        var saved = fixture.monitor.preferences
        saved.setKeyLighting(.agents, for: .usb, layout: fixture.layout)
        saved.setGlow(.dim, for: .bluetooth, layout: fixture.layout)
        let plan = LayerSetup(layout: fixture.layout, position: position, preferences: saved, groups: groups)
        XCTAssertEqual(plan.suggestions.map(\.keys), [[11, 12], [3]])
        XCTAssertEqual(plan.suggestions.map(\.choice.trigger), [.hold, .tap])
        XCTAssertEqual(plan.suggestions.last?.choice.id, fixture.rex.destinations.last?.reference)
        XCTAssertEqual(plan.skipped, 2)
        let all = Set(plan.suggestions.map(\.id))
        XCTAssertNil(plan.applying([], lightKeys: false, in: fixture.layout, to: saved))
        XCTAssertNil(plan.applying([.init(position: position, number: 1)], lightKeys: true, in: fixture.layout, to: saved))
        XCTAssertNil(plan.applying(all, lightKeys: true, in: fixture.layout, to: fixture.monitor.preferences))
        XCTAssertNil(plan.applying(all, lightKeys: true, in: fixture.base.layout, to: saved))
        let next = try XCTUnwrap(plan.applying(all, lightKeys: true, in: fixture.layout, to: saved))
        XCTAssertEqual(next.bindings.count, 4)
        XCTAssertEqual(Array(next.bindings.prefix(2)), saved.bindings)
        XCTAssertEqual(next.usbKeyLighting, .agents)
        XCTAssertEqual(next.bluetoothKeyLighting, .presses)
        XCTAssertEqual(next.bluetoothGlow, .dim)
        XCTAssertTrue(next.followApplications && next.focusLinkedApplications)
        XCTAssertEqual(next.binding(for: mic)?.trigger, .hold)
        XCTAssertTrue(LayerSetup(layout: fixture.layout, position: position, preferences: next, groups: groups)
            .suggestions.isEmpty)
        XCTAssertEqual(fixture.monitor.preferences.bindings.count, 2)
    }

    func testLayerIdentityComesFromItsMapAndAmbiguityIsSkipped() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let renamed = try DailySetupFixture.makeLayout(layerName: "Audio")
        let duplicate = try DailySetupFixture.makeLayout(layerName: "Audio", duplicate: true)
        let groups = try await fixture.choices()
        let plan = LayerSetup(layout: renamed, position: position, preferences: .initial, groups: groups)
        XCTAssertEqual(plan.suggestions.map(\.id.number), [11, 1, 2, 3])
        let invalid = LayerSetup(layout: duplicate, position: position, preferences: .initial, groups: groups)
        XCTAssertFalse(invalid.suggestions.contains { $0.id == mic })
        XCTAssertNotNil(invalid.micUnavailable)
        XCTAssertTrue(LayerSetup(layout: renamed, position: .init(profile: 0, layer: 7),
                                 preferences: .initial, groups: groups).suggestions.isEmpty)
        fixture.voice.count = 2
        let multi = LayerSetup(layout: renamed, position: position, preferences: .initial, groups: try await fixture.choices())
        XCTAssertFalse(multi.suggestions.contains { $0.id == mic })
        XCTAssertTrue(multi.micUnavailable?.contains("Choose") == true)
        fixture.voice.count = 0
        let missing = LayerSetup(layout: renamed, position: position, preferences: .initial, groups: try await fixture.choices())
        XCTAssertEqual(missing.micUnavailable, fixture.voice.emptyMessage)
    }

    func testSourcesRequireAnExplicitChoiceExceptWhenLocalPinsIdentifyOne() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let rexGroups = try await fixture.choices()
        let workshop = try await ActionLibrary([WorkshopAgent()]).discover().groups
        let groups = rexGroups + workshop
        let saved = fixture.monitor.preferences
        let suggested = LayerSetup(layout: fixture.layout, position: position, preferences: saved, groups: groups)
        XCTAssertEqual(suggested.selectedSource, fixture.rex.destinations.first?.reference.action)

        let otherLayer = LayerPosition(profile: position.profile, layer: 3)
        let unassigned = LayerSetup(layout: fixture.layout, position: otherLayer, preferences: saved, groups: groups)
        XCTAssertNil(unassigned.selectedSource)
        XCTAssertTrue(unassigned.suggestions.isEmpty)

        let selection = LayerSetup.AgentSource.selected(WorkshopAgent.actionID)
        let first = LayerSetup(layout: fixture.layout, position: position, preferences: saved, groups: groups, source: selection)
        let agents = first.suggestions.filter { $0.choice.id.action == WorkshopAgent.actionID }
        XCTAssertEqual(agents.map(\.id.number), [3, 4, 5, 6])
        XCTAssertEqual(agents.map(\.choice.id), (1...4).map(WorkshopAgent.reference))
        let mixed = try XCTUnwrap(first.applying(Set(agents.map(\.id)), lightKeys: false, in: fixture.layout, to: saved))
        XCTAssertEqual(Array(mixed.bindings.prefix(2)), saved.bindings)
        XCTAssertNil(LayerSetup(layout: fixture.layout, position: position, preferences: mixed, groups: groups).selectedSource)

        let reuse = LayerSetup(layout: fixture.layout, position: otherLayer, preferences: mixed, groups: groups, source: selection)
        XCTAssertEqual(reuse.suggestions.map(\.id.number), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(reuse.suggestions.first?.choice.id, agents.first?.choice.id)
    }

    func testChangingSourceRequiresChoosingTheNewSuggestionAtNarrowWidth() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let rexGroups = try await fixture.choices()
        let rexSource = try XCTUnwrap(rexGroups.first { $0.descriptor.role == .agent })
        let groups = rexGroups + (try await ActionLibrary([WorkshopAgent()]).discover()).groups
        var draft = PadPreferences.initial
        let view = LayerSetupView(layout: fixture.layout, position: position,
                                  preferences: Binding(get: { draft }, set: { draft = $0 }),
                                  groups: groups, bindings: fixture.monitor.bindings.picker,
                                  refresh: { XCTFail("Unexpected refresh") }, close: {})
        let window = OffscreenWindow(view.environment(\.accessibilityEnabled, true), size: .init(width: 390, height: 520))
        defer { window.close() }
        try await window.settle()
        let picker = try XCTUnwrap(window.controls(NSPopUpButton.self).first)
        XCTAssertEqual(picker.titleOfSelectedItem, "Choose a source…")
        XCTAssertTrue(window.host.bounds.contains(picker.convert(picker.bounds, to: window.host)))

        picker.selectItem(withTitle: "Workshop")
        XCTAssertTrue(picker.sendAction(try XCTUnwrap(picker.action), to: try XCTUnwrap(picker.target)))
        try await window.settle()
        try await press("Key 1 · Workshop thread 1", .checkBox, in: window)
        picker.selectItem(withTitle: rexSource.name)
        XCTAssertTrue(picker.sendAction(try XCTUnwrap(picker.action), to: try XCTUnwrap(picker.target)))
        try await window.settle()
        try await press("Add to draft", .button, in: window)
        XCTAssertEqual(draft.bindings.map(\.id), [mic])
    }

    func testMicFallbackOffersKeystrokeReviewWithoutADictationProvider() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let groups = try await ActionLibrary([HeldShortcutActions()]).discover().groups
        var view = LayerSetupView(layout: fixture.layout, position: position, preferences: .constant(.initial),
                                  groups: groups, bindings: fixture.monitor.bindings.picker,
                                  refresh: { XCTFail("Unexpected refresh") }, close: {})
        view.access = .init(canPost: { false }, request: {
            XCTFail("Unexpected permission prompt")
            return false
        }, open: { _ in XCTFail("Unexpected app launch") })
        let window = OffscreenWindow(view.environment(\.accessibilityEnabled, true), size: .init(width: 390, height: 400))
        defer { window.close() }
        try await window.settle()
        XCTAssertNotNil(try control("Review keystroke access…", .button, window.host))
        XCTAssertTrue(text(in: window.host).contains { $0.contains("record a global shortcut") })
    }

    func testEachVoiceModeExplainsThePhysicalGestureAndPreservesPairedEdges() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        for (example, prompt) in FixtureVoice.prompts.sorted(by: { $0.key < $1.key }) {
            fixture.voice.mode = example
            let label = prompt.gesture
            let groups = try await fixture.choices()
            let plan = LayerSetup(layout: fixture.layout, position: position, preferences: monitor.preferences, groups: groups)
            let assignment = try XCTUnwrap(plan.suggestions.first { $0.id == self.mic })
            XCTAssertEqual(assignment.choice.gestureLabel, label)
            let proposed = try XCTUnwrap(plan.applying([mic], lightKeys: false, in: fixture.layout, to: monitor.preferences))
            let saved = try XCTUnwrap(proposed.binding(for: mic))
            XCTAssertEqual(saved.gesture, .hold)
            XCTAssertEqual(saved.gestureLabel(using: monitor.bindings.descriptor(for: saved.target)), label)
            let setup = LayerSetupView(layout: fixture.layout, position: position, preferences: .constant(monitor.preferences),
                                       groups: groups, bindings: monitor.bindings.picker, refresh: { XCTFail() }, close: { XCTFail() })
            let window = OffscreenWindow(setup.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
                                         size: .init(width: 444, height: 384))
            defer { window.close() }
            try await window.settle()
            XCTAssertTrue(text(in: window.host).contains { $0.contains(prompt.guidance) })
            if example == "doubleTap" { try window.captureFixture("Double-tap") }
            if example == "hybrid" { try window.captureFixture("Hybrid") }
        }
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertEqual(monitor.preferences.bindings.count, 2)
    }

    func testSplitMicDoesNotSilentlyPickOneSideOfAWideKey() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        var split = fixture.monitor.preferences
        split.wideCaps = []
        let plan = LayerSetup(layout: fixture.layout, position: position, preferences: split,
                              groups: try await fixture.choices())
        XCTAssertTrue(plan.micUnavailable?.contains("Device → Keycaps") == true)
        XCTAssertFalse(plan.suggestions.contains { $0.choice.id.action == FixtureVoice.actionID })
        XCTAssertFalse(plan.suggestions.contains { [11, 12].contains($0.id.number) })
    }

    func testClosedTalkerSkipsNewSuggestionsAndNeverBlocksExistingRex() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        fixture.voice.mode = "hybrid"
        let monitor = fixture.monitor
        let plan = LayerSetup(layout: fixture.layout, position: position, preferences: monitor.preferences,
                              groups: try await fixture.choices())
        let next = try XCTUnwrap(plan.applying([mic], lightKeys: true, in: fixture.layout, to: monitor.preferences))
        fixture.voice.blocked = "Talker is closed."
        let closed = LayerSetup(layout: fixture.layout, position: position, preferences: monitor.preferences,
                                groups: try await fixture.choices())
        XCTAssertEqual(closed.micUnavailable, fixture.voice.blocked)
        XCTAssertFalse(closed.suggestions.contains { $0.id == mic })
        let saved = await monitor.savePreferences(next, revision: monitor.settingsRevision)
        XCTAssertTrue(saved)
        let review = try await monitor.prepareBindings()
        XCTAssertEqual(review.count, 2)
        XCTAssertEqual(review.rows.count, 3)
        XCTAssertFalse(review.canRemember)
        XCTAssertTrue(review.unavailable.contains("Talker is closed."))
        let enabled = await monitor.enableBindings(review, includeLayerSettings: true)
        XCTAssertTrue(enabled)
        monitor.receive(.activity(1, .edge(route: "SA_23", down: true), 100, .ready, true))
        await monitor.bindings.job?.value
        XCTAssertNil(monitor.bindings.heldKey)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.base.feed.lights.isEmpty)
        monitor.receive(.activity(1, .edge(route: "SA_23", down: false), 1_000, .ready, false))
        XCTAssertTrue(monitor.bindings.enabled)
    }

    func testGesturePickerEditsOnlyOnePinAndNeverReclassifiesTalkerEdges() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        monitor.openSettings()
        let sheet = OffscreenWindow(PadSettings(monitor: monitor, position: position, key: 1, page: .bindings)
            .environment(\.accessibilityEnabled, true), size: .init(width: 640, height: 440))
        defer { sheet.close() }
        try await sheet.settle()
        XCTAssertLessThanOrEqual(sheet.host.bounds.width, 640)
        XCTAssertEqual(try control("Shortcut…", .button, sheet.host).isAccessibilityEnabled?(), true)
        try await sheet.pick("Long press")
        XCTAssertTrue(text(in: sheet.host).contains { $0.contains("500 ms") })
        try await sheet.pick("Double tap")
        XCTAssertTrue(text(in: sheet.host).contains { $0.contains("250 ms") })
        try sheet.captureFixture("Gesture")
        XCTAssertFalse(text(in: sheet.host).contains("Edit Keys 11 + 12"))
        try await submitSettings(.save, in: sheet, monitor: monitor)
        monitor.openSettings()
        let mic = OffscreenWindow(PadSettings(monitor: monitor, position: position, key: 11, page: .bindings)
            .environment(\.accessibilityEnabled, true), size: .init(width: 348, height: 440))
        defer { mic.close() }
        try await mic.settle()
        try await press("Assign Talker · Hold to talk", .button, in: mic)
        XCTAssertFalse(mic.controls(NSSegmentedControl.self).contains {
            $0.segmentCount == 3 && $0.label(forSegment: 0) == "Tap"
        })
        XCTAssertEqual(try fixture.base.store.load().preferences.bindings.count, 2)
        try await submitSettings(.save, in: mic, monitor: monitor)
        let stored = try fixture.base.store.load().preferences.bindings
        XCTAssertEqual(stored.map(\.gesture), [.doubleTap, .tap, .hold])
        let review = OffscreenWindow(ReviewBindings(monitor: monitor, close: {})
            .environment(\.accessibilityEnabled, true), size: .init(width: 528, height: 545))
        defer { review.close() }
        try await review.settle()
        let labels = text(in: review.host)
        XCTAssertTrue(labels.contains { $0.contains("Key 1 · Double tap") })
        XCTAssertTrue(labels.contains { $0.contains("Keys 11 + 12 · Hold") })
        XCTAssertTrue(fixture.voice.events.isEmpty)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
    }

    func testUpgradeShowsOneReviewPathAndDirectBindingsAtTheMinimumWindowSize() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let window = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 778, height: 576), style: .titled)
        defer { window.close() }
        try await window.settle()
        XCTAssertEqual(window.host.bounds.width, 778)
        let labels = text(in: window.host)
        XCTAssertNotNil(try control("Edit binding for key 1", .button, window.host))
        XCTAssertEqual(labels.filter { $0 == "Check setup…" }.count, 1)
        XCTAssertFalse(labels.contains("Review layer order…"))
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.bindings.enabled)
        try window.captureFixture("Upgrade")
        monitor.setBrowsing(true)
        try await window.settle()
        let browse = text(in: window.host)
        XCTAssertTrue(browse.contains("Edit binding for key 1"))
        XCTAssertFalse(browse.contains("Check setup…"))
    }

    func testSaveInBrowseNeverRequestsLiveReview() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        monitor.setBrowsing(true)
        monitor.openSettings()
        let sheet = OffscreenWindow(PadSettings(monitor: monitor, position: position, key: 1,
                                                page: .bindings, requestReview: { XCTFail("Unexpected Live review") })
            .environment(\.accessibilityEnabled, true), size: .init(width: 640, height: 440))
        defer { sheet.close() }
        try await sheet.settle()
        try await sheet.pick("Long press")
        try await submitSettings(.save, in: sheet, monitor: monitor)
        XCTAssertTrue(monitor.browsing)
        XCTAssertEqual(try fixture.base.store.load().preferences.bindings.first?.gesture, .longPress)
        XCTAssertFalse(monitor.bindings.enabled)
    }

    func testLightingOffersReviewWithoutChangingBindingsOrEnablingThem() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        let initial = monitor.preferences
        monitor.openSettings()
        var reviews = 0
        let sheet = OffscreenWindow(PadSettings(monitor: monitor, position: position, page: .lights,
                                                requestReview: { reviews += 1 })
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
            size: .init(width: 716, height: 510))
        defer { sheet.close() }
        try await sheet.settle()
        let labels = text(in: sheet.host)
        XCTAssertTrue(labels.contains { $0.contains("between presses") })
        XCTAssertEqual(labels.filter { $0 == "+ Agents" }.count, 2)
        try await sheet.pick("+ Agents")
        let enabled = text(in: sheet.host)
        XCTAssertTrue(enabled.contains { $0.contains("focused agent key is brighter") })
        XCTAssertFalse(enabled.contains("Review layer order…"))
        try sheet.captureFixture("Agent-lighting")
        try await submitSettings(.saveAndReview, in: sheet, monitor: monitor)
        XCTAssertEqual(reviews, 1)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.mappingConfirmed)
        var expected = initial
        expected.setKeyLighting(.agents, for: .bluetooth, layout: fixture.layout)
        XCTAssertEqual(try fixture.base.store.load().preferences, expected)
        XCTAssertTrue(fixture.base.feed.lights.isEmpty)
    }

    func testNativeSetupSaveReviewAndMergedMicFromExistingTwoPins() async throws {
        let fixture = try await DailySetupFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        monitor.openSettings()
        var draft = SettingsDraft(monitor.preferences, revision: try XCTUnwrap(monitor.settingsRevision))
        let state = Binding(get: { draft }, set: { draft = $0 })
        let initial = monitor.preferences
        let groups = try await fixture.choices()
        var closed = false
        let setup = LayerSetupView(layout: fixture.layout, position: position, preferences: state.value,
                                   groups: groups, bindings: monitor.bindings.picker, refresh: { XCTFail() }, close: { closed = true })
        let popover = OffscreenWindow(setup.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
                                      size: .init(width: 444, height: 360))
        defer { popover.close() }
        try await popover.settle()
        try await press("Light up assigned keys on press", .checkBox, in: popover)
        try popover.captureFixture("Quick-setup")
        XCTAssertEqual(monitor.preferences, initial)
        try await press("Add to draft", .button, in: popover)
        XCTAssertTrue(closed)
        XCTAssertEqual(draft.value.bindings.map(\.keys), [[1], [2], [11, 12]])
        XCTAssertEqual(try fixture.base.store.load().preferences, initial)
        var requestedReviews = 0
        let editor = SettingsEditor(monitor: monitor, draft: state, position: position, key: nil, page: .layerTools) {
            XCTAssertFalse(monitor.bindings.enabled)
            XCTAssertEqual(monitor.preferences, draft.value)
            requestedReviews += 1
        }
        let sheet = OffscreenWindow(editor.background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true), size: .init(width: 716, height: 510))
        defer { sheet.close() }
        try await sheet.settle()
        XCTAssertNotNil(try control("Quick setup…", .button, sheet.host))
        XCTAssertNotNil(try control("Paste binding request…", .button, sheet.host))
        try sheet.captureFixture("Bindings")
        XCTAssertEqual(requestedReviews, 0)
        try await submitSettings(.saveAndReview, in: sheet, monitor: monitor)
        XCTAssertEqual(requestedReviews, 1)
        XCTAssertFalse(monitor.editing)
        XCTAssertEqual(try fixture.base.store.load().preferences, draft.value)
        XCTAssertFalse(monitor.bindings.enabled)
        XCTAssertFalse(monitor.layerActionsReady)
        XCTAssertFalse(monitor.mappingConfirmed)
        monitor.beginBindingReview()
        let review = OffscreenWindow(ReviewBindings(monitor: monitor, close: monitor.endBindingReview)
            .environment(\.accessibilityEnabled, true), size: .init(width: 528, height: 565))
        defer { review.close() }
        try await review.settle()
        try await press("I checked the order. Enable app linking and pad lights.", .checkBox, in: review)
        try review.captureFixture("Review")
        try await press("Use this setup", .button, in: review)
        XCTAssertEqual(monitor.bindings.active.count, 3)
        XCTAssertTrue(monitor.layerActionsReady)
        XCTAssertTrue(fixture.voice.events.isEmpty)
        let visible = PreviewVisibility()
        visible.visible = true
        let screen = OffscreenWindow(PreviewWindow(monitor: monitor, selection: .key(11), visibility: visible)
            .environment(\.accessibilityEnabled, true), size: .init(width: 916, height: 642))
        defer { screen.close() }
        try await screen.settle()
        XCTAssertNotNil(try control("Activity", .button, screen.host))
        XCTAssertFalse(text(in: screen.host).contains("Clear all"))
        let activity = OffscreenWindow(DeviceActivity(monitor: monitor).environment(\.accessibilityEnabled, true))
        defer { activity.close() }
        try await activity.settle()
        XCTAssertNotNil(try control("Clear all", .link, activity.host))
        try await press("Summary…", .link, in: activity)
        XCTAssertTrue(text(in: activity.host).contains("Session summary"))
        try await press("Back to activity", .link, in: activity)
        XCTAssertTrue(text(in: activity.host).contains("Device activity"))
        XCTAssertNotNil(try control("Edit binding for key 11", .button, screen.host))
        XCTAssertNotNil(try control("Test gestures", .button, screen.host))
        monitor.receive(.activity(1, .edge(route: "SA_24", down: true), 100, .ready, true))
        await monitor.bindings.job?.value
        monitor.receive(.activity(1, .edge(route: "SA_23", down: true), 150, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_24", down: false), 200, .ready, true))
        try await screen.settle()
        XCTAssertEqual(fixture.voice.events, ["down"])
        XCTAssertEqual(monitor.bindings.heldKey, mic)
        XCTAssertEqual(monitor.feedback.indicators[mic], .shortcut)
        let request = try XCTUnwrap(fixture.base.feed.lights.last)
        XCTAssertEqual(request.keys, [11, 12])
        XCTAssertEqual(request.appearance, .solid(color: 0xff0000, brightness: 0.25))
        monitor.receive(.keyLighting(1, position, .init(restoring: false, count: 2, status: .sent)))
        monitor.receive(.keyLighting(1, position, .init(restoring: false, count: 2, status: .accepted)))
        try await screen.settle()
        XCTAssertEqual(monitor.keyLightReport?.summary, "2 key lights · Update acknowledged")
        try screen.captureFixture("Mic-held")
        screen.close()
        monitor.receive(.activity(1, .edge(route: "SA_23", down: false), 1_200, .ready, false))
        XCTAssertEqual(monitor.session.completed, 1)
        XCTAssertEqual(fixture.voice.events, ["down", "up"])
        XCTAssertEqual(fixture.base.feed.lights.last?.appearance, .clear)
        monitor.receive(.keyLighting(1, position, .init(restoring: true, count: 2, status: .sent)))
        monitor.receive(.keyLighting(1, position, .init(restoring: true, count: 2, status: .unconfirmed)))
        XCTAssertEqual(monitor.keyLightReport?.summary, "2 key lights · Reset unconfirmed")
        let summary = OffscreenWindow(SessionSummary(monitor: monitor)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.accessibilityEnabled, true), size: .init(width: 394, height: 344))
        defer { summary.close() }
        try await summary.settle()
        let labels = text(in: summary.host)
        for label in ["1 down · 1 up", "2 key lights · Reset unconfirmed", "2 key lights · Update acknowledged"] {
            XCTAssertTrue(labels.contains { $0.contains(label) }, "Missing \(label)")
        }
        XCTAssertFalse(labels.contains { $0.contains("Example Agent") })
        try summary.captureFixture("Summary")
        monitor.resetCounts()
        try await summary.settle()
        XCTAssertTrue(text(in: summary.host).contains { $0.contains("0 down · 0 up") })
        XCTAssertNil(monitor.keyLightReport)
        XCTAssertTrue(fixture.rex.focused.isEmpty)
        XCTAssertTrue(fixture.base.feed.selections.isEmpty)
    }
}
