import AppKit
import BeckonActions
import RexFocus
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PreviewWindowTests: XCTestCase, OffscreenControls {
    func testStaleGeometryDoesNotPresentOldCountsOrAReadyMenu() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 10, .ready, true))
        monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 50, .ready, false))
        func key() -> ControlInspection {
            let controls = ControlLayoutPresentation(layer: monitor.session.layout?[PreviewFixture.first],
                                                     caps: monitor.preferences.caps,
                                                     trackingPaused: monitor.session.needsLayoutCheck)
            return ControlInspection(session: monitor.session, position: PreviewFixture.first, presentation: controls[.key(1)])
        }
        XCTAssertEqual(key().count, 1)
        monitor.receive(.preferencesChanged(try XCTUnwrap(monitor.settingsRevision)))
        XCTAssertNil(key().count)
        XCTAssertNil(key().lastDuration)
        XCTAssertNil(key().presentation.eligibility)
        XCTAssertTrue(monitor.session.menuStatus(browsing: false)
            .contains("Check layout"))
        await monitor.loadPreferences()
        XCTAssertEqual(key().count, 1)
    }

    func testWindowCannotRestartListenerDuringAnInactiveSession() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let lifecycle = PreviewListeningLifecycle(monitor: fixture.monitor)
        let workspace = NotificationCenter()
        lifecycle.observe(workspace)
        defer { lifecycle.end() }
        await fixture.monitor.loadPreferences()
        fixture.monitor.start()
        fixture.connect(1)
        let window = OffscreenWindow(PreviewWindow(monitor: fixture.monitor, listening: lifecycle))
        defer { window.close() }
        try await window.settle()
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try await window.settle()
        XCTAssertTrue(lifecycle.willResume)
        try await window.keyEquivalent("l", keyCode: 37, modifiers: .command)
        XCTAssertFalse(lifecycle.willResume)
        try await window.keyEquivalent("l", keyCode: 37, modifiers: .command)
        XCTAssertFalse(fixture.monitor.session.link.running)
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try await window.settle()
        XCTAssertFalse(fixture.monitor.session.link.running)
    }

    func testExplicitSuspensionSurvivesDisconnectAndReconnect() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        await fixture.monitor.loadPreferences()
        fixture.monitor.start()
        fixture.connect(1)
        let delegate = PreviewDelegate(monitor: fixture.monitor)
        let window = OffscreenWindow(PreviewWindow(monitor: fixture.monitor).environment(\.accessibilityEnabled, true))
        window.window.delegate = delegate

        fixture.monitor.setBrowsing(true)
        try await window.settle()
        XCTAssertTrue(fixture.monitor.browsing)

        fixture.monitor.receive(.link(.waiting))
        try await window.settle()
        fixture.connect(2, on: PreviewFixture.second)
        try await window.settle()
        XCTAssertTrue(fixture.monitor.browsing)
        XCTAssertNotNil(try control("Return to pad", .button, window.host))

        fixture.monitor.browse(PreviewFixture.second)
        window.close()
        XCTAssertEqual(fixture.monitor.browsedPosition, PreviewFixture.second)
        fixture.monitor.reloadLayout()
        fixture.connect(3, withoutSecondLayer: true)
        XCTAssertEqual(fixture.monitor.browsedPosition, PreviewFixture.second)
        XCTAssertEqual(fixture.monitor.displayedPosition, PreviewFixture.first)
        XCTAssertFalse(fixture.monitor.following)
        XCTAssertTrue(fixture.monitor.session.menuStatus(browsing: true)
            .contains("Browse"))

        let reopened = OffscreenWindow(PreviewWindow(monitor: fixture.monitor).environment(\.accessibilityEnabled, true),
                                       size: NSSize(width: 778, height: 576))
        defer { reopened.close() }
        try await reopened.settle()
        XCTAssertNotNil(try control("Return to pad", .button, reopened.host))
        try await press("Return to pad", .button, in: reopened)
        XCTAssertFalse(fixture.monitor.browsing)
    }

    func testEscapeEndsGestureRehearsalAndClosingDuringATestPausesFollowing() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.monitor.start()
        fixture.connect(1)
        let key = PhysicalKey(position: PreviewFixture.first, number: 1)
        fixture.monitor.test(key)
        XCTAssertEqual(fixture.monitor.testKey, key)

        let delegate = PreviewDelegate(monitor: fixture.monitor)
        let window = OffscreenWindow(PreviewWindow(monitor: fixture.monitor))
        window.window.delegate = delegate
        try await window.settle()
        try await window.keyEquivalent("\u{1b}", keyCode: 53)
        XCTAssertNil(fixture.monitor.testKey)
        XCTAssertFalse(fixture.monitor.browsing)

        fixture.monitor.test(key)
        window.close()
        XCTAssertNil(fixture.monitor.testKey)
        XCTAssertTrue(fixture.monitor.browsing)
    }

    func testVendorCountsRemainVisibleWithoutRehearsalAndMacrosHaveNoCount() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.monitor.start()
        fixture.connect(1, on: PreviewFixture.second)
        fixture.monitor.receive(.activity(1, .edge(route: "KV_OAI_ACT10", down: true), 10, .ready, true))
        fixture.monitor.receive(.activity(1, .edge(route: "KV_OAI_ACT10", down: false), 42, .ready, false))
        let session = fixture.monitor.session
        let editing = ControlLayoutPresentation(layer: fixture.layout[PreviewFixture.second],
                                                caps: [try XCTUnwrap(KeyPair(11, 12))])
        let home = ControlLayoutPresentation(layer: fixture.layout[PreviewFixture.first], caps: [])
        let vendor = ControlInspection(session: session, position: PreviewFixture.second, presentation: editing[.key(2)])
        let firstLayer = ControlInspection(session: session, position: PreviewFixture.first, presentation: home[.key(2)])
        let macro = ControlInspection(session: session, position: PreviewFixture.second, presentation: editing[.key(11)])
        XCTAssertEqual(vendor.count, 1)
        XCTAssertEqual(vendor.lastDuration, 32)
        XCTAssertEqual(vendor.presentation.eligibility, .vendorIntegration(key: 2))
        XCTAssertNil(firstLayer.count)
        XCTAssertNil(macro.count)
        XCTAssertEqual(macro.presentation.name, "Dictate")
        XCTAssertTrue(macro.presentation.detail.contains("Device macro"))
    }

    func testLayerNavigationKeepsPreviewProfileChangesOffThePad() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.monitor.start()
        fixture.connect(1)
        let live = LayerNavigation(layout: fixture.layout, position: PreviewFixture.first,
                                   active: PreviewFixture.first, browsing: false)
        let workshop = LayerPosition(profile: 1, layer: 1)
        XCTAssertNil(live.adjacent(-1))
        XCTAssertEqual(live.adjacent(1), PreviewFixture.second)
        XCTAssertFalse(live.canSelect(workshop))

        fixture.monitor.browse(try XCTUnwrap(live.previewProfile(1)))
        XCTAssertTrue(fixture.monitor.browsing)
        XCTAssertEqual(fixture.monitor.displayedPosition, workshop)
        XCTAssertEqual(fixture.monitor.session.active, PreviewFixture.first)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        let browse = LayerNavigation(layout: fixture.layout, position: workshop,
                                     active: PreviewFixture.first, browsing: true)
        XCTAssertNil(browse.adjacent(1))
        XCTAssertEqual(browse.previewProfile(0), PreviewFixture.first)
    }

    func testSavedLayerOutsideLiveRangeAllowsInspectionWithoutBindingAssignment() async throws {
        let rex = PreviewRex()
        let fixture = try PreviewFixture(rex: rex)
        defer { fixture.remove() }
        let layers = (1...7).map { number in
            """
            {"name":"Saved \(number)","layout":{"keymap":[["SA_1","KC_TAB"],["C","D","E","F"],
              ["G","H","I","J"],["K","L","M"]]}}
            """
        }.joined(separator: ",")
        let layout = try InputLayout(keymap: Data("""
            {"profiles":[{"name":"Extended","layers":[\(layers)]}]}
            """.utf8), actions: Data(#"{"smartActions":{"SA_1":{"type":"API","name":"Saved action","payload":{"id":"fixture.saved"}}}}"#.utf8))
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        monitor.receive(.connected(1, .bluetooth, .success(layout)))
        monitor.receive(.activity(1, .layer(PreviewFixture.first), 0, .ready, false))

        let saved = LayerPosition(profile: 0, layer: 7)
        XCTAssertEqual(layout[saved]?.rehearsalEligibility(for: 1), .eligible)
        XCTAssertTrue(LayerNavigation(layout: layout, position: PreviewFixture.first,
                                      active: PreviewFixture.first, browsing: true).canSelect(saved))
        XCTAssertFalse(LayerNavigation(layout: layout, position: PreviewFixture.first,
                                       active: PreviewFixture.first, browsing: false).canSelect(saved))
        monitor.browse(saved)
        XCTAssertEqual(monitor.displayedPosition, saved)

        func accessibility(_ view: NSView) -> [(label: String, value: String)] {
            func read(_ node: AnyObject, depth: Int) -> [(label: String, value: String)] {
                if node.accessibilityRole?() == .staticText || node.accessibilityRole?() == .button {
                    let label: String? = node.accessibilityLabel?()
                    let value: String? = node.accessibilityValue?()
                    return [(label ?? "", value ?? "")]
                }
                guard depth < 8 else { return [] }
                return (node.accessibilityChildren?() ?? []).flatMap { read($0 as AnyObject, depth: depth + 1) }
            }
            return read(view, depth: 0)
        }

        let window = OffscreenWindow(PreviewWindow(monitor: monitor).environment(\.accessibilityEnabled, true),
                                     size: .init(width: 778, height: 576), style: .titled)
        defer { window.close() }
        try await window.settle()
        let preview = accessibility(window.host)
        let guidance = "Bindings work on layers 1–6."
        XCTAssertTrue(preview.contains { $0.value.contains(guidance) || $0.label.contains(guidance) })
        XCTAssertTrue(preview.contains { $0.label == "Key 1" && $0.value == "Saved action" })
        XCTAssertFalse(preview.contains { $0.label == "Edit binding for key 1" })

        let settings = OffscreenWindow(BindingSettings(
            layout: monitor.session.layout, bindings: monitor.bindings.picker, preferences: .constant(monitor.preferences),
            position: saved, number: 1, editable: true
        ).environment(\.accessibilityEnabled, true), size: .init(width: 640, height: 440), style: .titled)
        defer { settings.close() }
        try await settings.settle()
        let editor = accessibility(settings.host)
        XCTAssertTrue(editor.contains { $0.value.contains(guidance) || $0.label.contains(guidance) })
        XCTAssertFalse(editor.contains { $0.label == "Inspect Key 1" })
        XCTAssertFalse(editor.contains { $0.label.hasPrefix("Assign ") || $0.label.hasPrefix("Edit Key ") })
        XCTAssertEqual(monitor.session.active, PreviewFixture.first)
        XCTAssertTrue(monitor.preferences.bindings.isEmpty)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        XCTAssertTrue(rex.focused.isEmpty)
    }

    func testLegendsAndSolidLightingComeFromTheDisplayedLayer() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.connect(1)
        let pair = try XCTUnwrap(KeyPair(11, 12))
        let homeLayer = try XCTUnwrap(fixture.layout[PreviewFixture.first])
        let editingLayer = try XCTUnwrap(fixture.layout[PreviewFixture.second])
        let home = ControlLayoutPresentation(layer: homeLayer, caps: [pair])
        let editing = ControlLayoutPresentation(layer: editingLayer, caps: [pair])
        let offline = ControlLayoutPresentation(layer: nil, caps: [pair])
        XCTAssertEqual(home[.key(11)].legends.map(\.title), ["Talk left", "Talk right"])
        XCTAssertEqual(editing[.key(11)].legends.map(\.title), ["Dictate"])
        XCTAssertEqual(offline[.key(11)].legends.map(\.title), ["?"])
        XCTAssertEqual(homeLayer.lighting.underglow.pattern, LightPattern(style: .effect(.solid), rgb: 0x7E59FF, brightness: 0.8, speed: 0.5))
        XCTAssertNil(editingLayer.lighting.underglow.pattern)
        XCTAssertEqual(editingLayer.lighting.backlight.pattern?.style, .effect(.rainbow))
        XCTAssertTrue(editingLayer.lighting.backlight.savedDescription.contains("Rainbow"))
        let workshop = try XCTUnwrap(fixture.layout[LayerPosition(profile: 1, layer: 1)])
        XCTAssertEqual(workshop.lighting.backlight.pattern, LightPattern(style: .effect(.breath), rgb: 0xFCB04E, brightness: 0.75, speed: 0.5))
        XCTAssertTrue(workshop.lighting.backlight.savedDescription.contains("Breath"))
    }

    func testFastFeedbackRepresentsCompletedContactAndNeverAFalseHold() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.monitor.start()
        fixture.connect(1)
        let key = PhysicalKey(position: PreviewFixture.first, number: 1)
        fixture.monitor.receive(.activity(1, .edge(route: "SA_1", down: true), 10, .ready, true))
        let down = try XCTUnwrap(fixture.monitor.session.history.first)
        XCTAssertNil(FastPressFeedback(down))
        XCTAssertTrue(fixture.monitor.session.isDown(key))
        fixture.monitor.receive(.activity(1, .edge(route: "SA_1", down: false), 11, .ready, false))
        let release = try XCTUnwrap(fixture.monitor.session.history.first)
        XCTAssertEqual(FastPressFeedback(release)?.key, key)
        XCTAssertFalse(fixture.monitor.session.isDown(key))
        XCTAssertEqual(fixture.monitor.session.counts[key], 1)
        fixture.monitor.receive(.activity(1, .edge(route: "SA_4", down: true), 12, .ready, true))
        fixture.monitor.receive(.activity(1, .edge(route: "SA_4", down: false), 13, .ready, false))
        let both = PressFeedbackSnapshot(session: fixture.monitor.session, position: key.position, enabled: true)
        XCTAssertEqual(Set(both.releases.filter { $0.id > down.id }.map(\.key.number)), [1, 7])
        fixture.connect(2)
        let reconnected = PressFeedbackSnapshot(session: fixture.monitor.session, position: key.position, enabled: true)
        XCTAssertTrue(reconnected.releases.isEmpty)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testNativeKeyLoopProvidesOneStopPerSelectableCap() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.connect(1)
        let pair = try XCTUnwrap(KeyPair(11, 12))

        func checkStops(caps: [KeyPair], expected: Int) async throws {
            let controls = ControlLayoutPresentation(layer: fixture.layout[PreviewFixture.first], caps: caps)
            let keypad = KeypadView(session: fixture.monitor.session, position: PreviewFixture.first,
                                    selection: .constant(.key(12)), controls: controls)
            let offscreen = OffscreenWindow(keypad.environment(\.accessibilityEnabled, true),
                                            size: .init(width: 400, height: 400), style: .titled)
            defer { offscreen.close() }
            try await offscreen.settle()
            let window = offscreen.window
            XCTAssertFalse(window.isVisible)
            let buttons = nodes(in: offscreen.host).filter { $0.accessibilityRole?() == .button }
            XCTAssertEqual(buttons.count, expected)
            let labels: [String] = buttons.compactMap { $0.accessibilityLabel?() }
            XCTAssertEqual(labels.sorted(), controls.faces.map(\.title).sorted())
            // AppKit omits buttons from Tab navigation when Keyboard Navigation is off.
            guard NSApp.isFullKeyboardAccessEnabled else { return }
            window.recalculateKeyViewLoop()
            XCTAssertTrue(window.makeFirstResponder(offscreen.host))
            var responders = Set<ObjectIdentifier>()
            for _ in 0...KeypadGeometry.slots.count {
                window.selectNextKeyView(nil)
                guard let next = window.firstResponder,
                      responders.insert(ObjectIdentifier(next)).inserted else { break }
            }
            XCTAssertEqual(responders.count, expected)
        }

        try await checkStops(caps: [pair], expected: KeypadGeometry.slots.count - 1)
        try await checkStops(caps: [], expected: KeypadGeometry.slots.count)
    }

    func testMergedFaceHasOneSelectionAndRetainsBothAssignmentsWhenPressed() throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        fixture.connect(1)
        let position = PreviewFixture.first
        let pair = try XCTUnwrap(KeyPair(11, 12))
        let merged = ControlLayoutPresentation(layer: fixture.layout[position], caps: [pair])
        let split = ControlLayoutPresentation(layer: fixture.layout[position], caps: [])

        let mergedFaces = merged.faces.filter { $0.contains(.key(11)) || $0.contains(.key(12)) }
        let splitFaces = split.faces.filter { $0.contains(.key(11)) || $0.contains(.key(12)) }
        XCTAssertEqual(mergedFaces.map(\.title), ["Keys 11 and 12"])
        XCTAssertEqual(splitFaces.map(\.title), ["Key 11", "Key 12"])
        XCTAssertEqual(splitFaces.filter { $0.contains(.key(12)) }.map(\.title), ["Key 12"])
        let face = try XCTUnwrap(mergedFaces.first)
        XCTAssertEqual(face.accessibilityValue(pressed: true),
                       "Talk left · Talk right, Pressed")
    }

}

@MainActor
final class OffscreenWindow<Content: View> {
    let window: NSWindow
    let host: NSHostingView<Content>

    init(_ content: Content, size: NSSize = NSSize(width: 888, height: 610),
         style: NSWindow.StyleMask = .borderless) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style,
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: content)
        window.contentView = host
        window.displayIfNeeded()
    }

    func settle() async throws {
        try await Task.sleep(nanoseconds: 100_000_000)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func controls<T: NSView>(_ type: T.Type) -> [T] {
        func find(_ view: NSView) -> [T] {
            if let match = view as? T { return [match] }
            return view.subviews.flatMap(find)
        }
        return find(host)
    }

    func segmentedControl(named label: String) throws -> NSSegmentedControl {
        try XCTUnwrap(controls(NSSegmentedControl.self).first { picker in
            (0..<picker.segmentCount).contains { picker.label(forSegment: $0) == label }
        }, "Missing segmented control containing \(label)")
    }

    func pick(_ label: String) async throws {
        try await settle()
        let control = try segmentedControl(named: label)
        let index = try XCTUnwrap((0..<control.segmentCount).first { control.label(forSegment: $0) == label })
        control.selectedSegment = index
        XCTAssertTrue(control.sendAction(try XCTUnwrap(control.action), to: try XCTUnwrap(control.target)))
        try await settle()
    }

    func keyEquivalent(_ character: String, keyCode: UInt16,
                       modifiers: NSEvent.ModifierFlags = []) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
        _ = window.performKeyEquivalent(with: event)
        try await settle()
    }

    func close() {
        window.close()
        window.contentView = nil
    }
}

@MainActor
final class PreviewFixture {
    nonisolated static let first = LayerPosition(profile: 0, layer: 1)
    nonisolated static let second = LayerPosition(profile: 0, layer: 2)
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString)
    let store: PadPreferenceStore
    let layout: InputLayout
    let oneLayer: InputLayout
    let monitor: PadMonitor
    let feed = PreviewFeed()

    init(rex: any RexControlling = LocalRex(), otherProviders: [any ActionProvider] = [],
         approvals: LocalApprovalStore? = nil) throws {
        store = PadPreferenceStore(url: root.appendingPathComponent("pad-layout.json"))
        let home = """
            {"name":"Home","linkedAppId":0,"lights":{"backlight":{"effect":"solid","color":4897535,"brightness":0.63},
             "underglow":{"effect":"solid","color":8280575,"brightness":0.8}},
             "layout":{"keymap":[["SA_1","KC_TAB"],["KC_VOLU","KC_VOLD","KC_MUTE","KC_ESC"],
                ["SA_4","SA_5","KC_NONE","KC_ENTER"],["SA_2","SA_3","KC_SPACE"]]}}
            """
        let editing = """
            {"name":"Editing","linkedAppId":1,"lights":{"backlight":{"effect":"rainbow","color":8388736,"brightness":0.7}},
             "layout":{"keymap":[["SA_6","KV_OAI_ACT10"],["KC_C","KC_V","KC_Z","KC_BSPC"],
                ["SA_7","SA_8","KC_UP","KC_DOWN"],["KA_A56","KA_A56","KC_ENTER"]]}}
            """
        let workshop = """
            {"name":"Tools","lights":{"backlight":{"effect":"breath","color":16560206,"brightness":0.75}},
             "layout":{"keymap":[["SA_1","KC_TAB"],["KC_VOLU","KC_VOLD","KC_MUTE","KC_ESC"],
                ["SA_4","SA_5","KC_NONE","KC_ENTER"],["SA_2","SA_3","KC_SPACE"]]}}
            """
        func keymap(_ layers: [String], includeExtraProfile: Bool = false) -> Data {
            let extra = includeExtraProfile ? #",{"name":"Workshop","layers":[\#(workshop)]}"# : ""
            return Data("""
                {"macros":[{"id":56,"name":"Dictate"}],"linkedApps":[
                  {"id":0,"name":"Dashboard","process":"fixture.dashboard"},
                  {"id":1,"name":"Example Editor","process":"fixture.editor"}],
                 "profiles":[{"name":"Example","layers":[\(layers.joined(separator: ","))]}\(extra)]}
                """.utf8)
        }
        let actions = Data("""
            {"smartActions":{
                "SA_1":{"type":"API","name":"Search","payload":{"id":"fixture.search"}},
                "SA_2":{"type":"API","name":"Talk left","payload":{"id":"fixture.left"}},
                "SA_3":{"type":"API","name":"Talk right","payload":{"id":"fixture.right"}},
                "SA_4":{"type":"API","name":"Home","payload":{"id":"fixture.home"}},
                "SA_5":{"type":"API","name":"Mute","payload":{"id":"fixture.mute"}},
                "SA_6":{"type":"API","name":"Record","payload":{"id":"fixture.record"}},
                "SA_7":{"type":"API","name":"Undo","payload":{"id":"fixture.undo"}},
                "SA_8":{"type":"API","name":"Paste","payload":{"id":"fixture.paste"}}
            }}
            """.utf8)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        layout = try InputLayout(keymap: keymap([home, editing], includeExtraProfile: true), actions: actions)
        oneLayer = try InputLayout(keymap: keymap([home]), actions: actions)
        monitor = PadMonitor(store: store, providers: [RexActions(rex)] + otherProviders, approvals: approvals) { [feed] _ in feed }
    }

    func connect(_ token: UInt64, on position: LayerPosition = first, withoutSecondLayer: Bool = false) {
        feed.approvalConnection = token
        monitor.receive(.connected(token, .bluetooth, .success(withoutSecondLayer ? oneLayer : layout)))
        monitor.receive(.activity(token, .layer(position), 0, .ready, false))
    }

    func remove() {
        monitor.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

final class PreviewFeed: PadFeed {
    @MainActor var approvalIdentity: PadFingerprint?
    @MainActor var approvalConnection: UInt64?

    @MainActor
    func fingerprint(connection: UInt64) async -> PadFingerprint? {
        connection == approvalConnection ? approvalIdentity : nil
    }

    @MainActor
    func permitsAction(_ check: LiveActionCheck, verifying consent: @MainActor () async -> Bool) async -> Bool {
        await consent()
    }

    private(set) var selections: [LayerPosition] = []
    private(set) var lights = [KeyLightingSelection]()
    func setKeyLighting(_ request: KeyLightingSelection) { lights.append(request) }

    func select(_ request: LayerSelection) {
        selections.append(request.position)
    }
}
