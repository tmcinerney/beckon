import AppKit
import SwiftUI
import XCTest

@testable import BeckonPreview
@testable import CreatorMicroMonitor

@MainActor
final class PadSettingsTests: XCTestCase, OffscreenControls {
    private func reviewedSettings(_ monitor: PadMonitor) throws -> OffscreenWindow<SettingsEditor> {
        monitor.openSettings()
        var draft = SettingsDraft(monitor.preferences, revision: try XCTUnwrap(monitor.settingsRevision))
        draft.review = try XCTUnwrap(monitor.mappingReview)
        XCTAssertTrue(draft.isDirty)
        return OffscreenWindow(SettingsEditor(monitor: monitor, draft: .constant(draft),
                                              position: PreviewFixture.first, key: nil, page: .apps),
                               size: NSSize(width: 716, height: 510), style: .titled)
    }

    func testPowerLabelsUseReportedValuesAndDoNotShowMissingChargeAsEmpty() async throws {
        for (value, expected) in [(0, 0), (22, 25), (55, 50), (72, 75), (100, 100)] {
            let power = try XCTUnwrap(PadPower(percent: value, charging: nil))
            XCTAssertEqual(power.symbol, "battery.\(expected)")
            XCTAssertEqual(power.summary, "\(value)%")
            XCTAssertNotNil(NSImage(systemSymbolName: power.symbol, accessibilityDescription: nil))
        }
        let charging = try XCTUnwrap(PadPower(percent: 29, charging: true))
        XCTAssertEqual(charging.symbol, "bolt.fill")
        XCTAssertEqual(charging.summary, "29% · Charging")
        let unknown = try XCTUnwrap(PadPower(percent: nil, charging: false))
        XCTAssertEqual(unknown.symbol, "questionmark.circle")
        XCTAssertEqual(unknown.summary, "Not charging")
    }

    func testFocusProblemStaysVisibleWhenLightingAlsoFails() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        var preferences = PadPreferences.initial
        preferences.setFocusing(true, layout: fixture.layout)
        preferences.setGlow(.dim, for: .bluetooth, layout: fixture.layout)
        _ = try fixture.store.save(preferences, replacing: fixture.store.load())
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))

        func status() -> String {
            PreviewStatus(monitor: monitor, bindings: monitor.bindings).footer(hint: "")
        }
        monitor.glowStatus = .rejected
        monitor.appFocusResult = .closed("Photos")
        XCTAssertTrue(status().contains("Photos is closed"))
        XCTAssertTrue(status().contains("declined the lighting preview"))
        monitor.appFocusResult = .ambiguous("Photos")
        XCTAssertTrue(status().contains("Multiple copies of Photos"))
        monitor.appFocusResult = .declined("Photos")
        XCTAssertTrue(status().contains("didn’t bring Photos forward"))
        monitor.appFocusResult = .focused("Photos")
        monitor.glowStatus = .unavailable
        XCTAssertTrue(status().contains("No complete lighting preset"))
        monitor.glowStatus = .unconfirmed
        XCTAssertTrue(status().contains("Preview sent. The pad didn’t confirm"))
        XCTAssertFalse(status().contains("No preview sent"))
    }

    func testLayerToAppAndLightingControlsSaveIndependently() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.openSettings()
        let window = OffscreenWindow(PadSettings(monitor: monitor, position: PreviewFixture.first, page: .apps),
                                     size: NSSize(width: 640, height: 440))
        defer { window.close() }
        try await window.settle()
        let switches = window.controls(NSSwitch.self)
        XCTAssertEqual(switches.count, 2)
        let reverse = try XCTUnwrap(switches.last)
        reverse.state = .on
        XCTAssertTrue(reverse.sendAction(try XCTUnwrap(reverse.action), to: try XCTUnwrap(reverse.target)))
        try await window.settle()
        try await submitSettings(.returnKey, in: window, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        XCTAssertTrue(monitor.preferences.focusLinkedApplications)
        monitor.openSettings()
        let device = OffscreenWindow(PadSettings(monitor: monitor, position: PreviewFixture.first, page: .lights),
                                     size: NSSize(width: 640, height: 440))
        defer { device.close() }
        try await device.settle()
        let options = device.controls(NSSegmentedControl.self).filter { $0.label(forSegment: 0) == "Device" }
        XCTAssertEqual(options.count, 2)
        try await device.pick("25% limit")
        try await submitSettings(.returnKey, in: device, monitor: monitor)
        let saved = try fixture.store.load().preferences
        XCTAssertTrue(saved.focusLinkedApplications)
        XCTAssertFalse(saved.followApplications)
        XCTAssertEqual(saved.glow(for: .bluetooth), .dim)
        XCTAssertEqual(saved.glow(for: .usb), .device)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testBluetoothKeyFeedbackCanBeSavedWithoutChangingUSBOrTheLayerPreset() async throws {
        let fixture = try PreviewFixture(rex: PreviewRex())
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.openSettings()
        let sheet = OffscreenWindow(PadSettings(monitor: monitor, position: PreviewFixture.first, page: .lights),
                                    size: NSSize(width: 716, height: 510))
        defer { sheet.close() }
        try await sheet.settle()
        let feedback = sheet.controls(NSSegmentedControl.self).filter { $0.label(forSegment: 0) == "Off" }
        XCTAssertEqual(feedback.count, 2)
        let bluetooth = try XCTUnwrap(feedback.first)
        XCTAssertEqual(bluetooth.label(forSegment: bluetooth.selectedSegment), "Off")
        try await sheet.pick("+ Agents")
        try await submitSettings(.returnKey, in: sheet, monitor: monitor)
        let saved = try fixture.store.load().preferences
        XCTAssertEqual(saved.bluetoothKeyLighting, .agents)
        XCTAssertEqual(saved.usbKeyLighting, .off)
        XCTAssertEqual(saved.bluetoothGlow, .device)
        XCTAssertEqual(saved.usbGlow, .device)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertTrue(saved.hasLightingOverrides)
        XCTAssertTrue(monitor.confirmMapping(try XCTUnwrap(monitor.mappingReview)))
        monitor.receive(.keyLighting(1, PreviewFixture.first, .init(restoring: false, count: 1, status: .rejected)))
        let status = PreviewStatus(monitor: monitor, bindings: monitor.bindings).footer(hint: "")
        XCTAssertTrue(status.contains("Key feedback paused"))
        XCTAssertTrue(status.contains("declined key feedback"))
        XCTAssertFalse(status.contains("USB"))
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testLayerFocusDelayCanBeEditedIndependentlyOfAppFollowing() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        var settings = PadPreferences.initial
        settings.setFocusing(true, layout: fixture.layout)
        _ = try fixture.store.save(settings, replacing: fixture.store.load())
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.openSettings()
        let window = OffscreenWindow(PadSettings(monitor: monitor, position: PreviewFixture.first, page: .apps),
                                     size: .init(width: 640, height: 440), style: .titled)
        defer { window.close() }
        try await window.settle()

        let delay = try window.segmentedControl(named: "600 ms")
        XCTAssertEqual(delay.label(forSegment: delay.selectedSegment), "600 ms")
        try await window.pick("1 s")
        XCTAssertEqual(try fixture.store.load().preferences.layerFocusDelay, .standard)
        try await submitSettings(.returnKey, in: window, monitor: monitor)
        let saved = try fixture.store.load().preferences
        XCTAssertEqual(saved.layerFocusDelay, .relaxed)
        XCTAssertTrue(saved.focusLinkedApplications)
        XCTAssertFalse(saved.followApplications)
        XCTAssertEqual(monitor.session.active, PreviewFixture.first)
        XCTAssertNil(monitor.appFocusJob)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testCancellingTheReviewCannotEnableAppSwitching() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        var preferences = PadPreferences.initial
        preferences.setFollowing(true, layout: fixture.layout)
        _ = try fixture.store.save(preferences, replacing: fixture.store.load())
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        let window = try reviewedSettings(monitor)
        defer { window.close() }
        try await window.settle()
        let toggle = try XCTUnwrap(window.controls(NSSwitch.self).first)
        window.window.recalculateKeyViewLoop()
        XCTAssertTrue(window.window.makeFirstResponder(toggle))
        if NSApp.isFullKeyboardAccessEnabled {
            window.window.selectNextKeyView(nil)
            let next = try XCTUnwrap(window.window.firstResponder as? NSView)
            XCTAssertFalse(next === toggle)
            XCTAssertTrue(window.host.bounds.contains(next.convert(next.bounds, to: window.host)))
        }
        XCTAssertFalse(monitor.mappingConfirmed)
        try await window.keyEquivalent("\u{1b}", keyCode: 53)
        XCTAssertFalse(monitor.editing)
        XCTAssertFalse(monitor.following, "Cancel must discard pending consent")
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testSaveConfirmsAManagedLayoutForOnlyThisConnectionWithoutRewritingIt() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        var preferences = PadPreferences.initial
        preferences.setFollowing(true, layout: fixture.layout)
        let source = PadPreferenceStore(url: fixture.root.appendingPathComponent("managed.json"))
        let original = try source.save(preferences, replacing: source.load())
        try FileManager.default.createSymbolicLink(at: fixture.store.url, withDestinationURL: source.url)
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        XCTAssertTrue(monitor.settingsManaged)
        monitor.start()
        fixture.connect(1)
        let window = try reviewedSettings(monitor)
        defer { window.close() }
        try await window.settle()
        XCTAssertFalse(monitor.following)
        try await submitSettings(.returnKey, in: window, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        XCTAssertTrue(monitor.mappingConfirmed)
        XCTAssertTrue(monitor.following)
        XCTAssertEqual(try source.load(), original)
        XCTAssertTrue(try fixture.store.load().isReadOnly)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
        await monitor.focused(.init(bundleID: "fixture.editor", path: nil, pid: 101))?.value
        XCTAssertEqual(fixture.feed.selections, [PreviewFixture.second])
        fixture.connect(2)
        XCTAssertFalse(monitor.mappingConfirmed)
        XCTAssertFalse(monitor.following)
        await monitor.focused(.init(bundleID: "fixture.editor", path: nil, pid: 101))?.value
        XCTAssertEqual(fixture.feed.selections, [PreviewFixture.second])
    }

    func testLayerDetailsHasOneKeyboardActionAndNeverSelectsAPadLayerOnOpen() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let layer = try XCTUnwrap(fixture.layout[PreviewFixture.first])
        var opened = 0
        let window = OffscreenWindow(LayerDetails(layout: fixture.layout, position: PreviewFixture.first,
                                                  layer: layer, openAppSwitching: { opened += 1 })
            .environment(\.accessibilityEnabled, true),
                                     size: NSSize(width: 340, height: 310), style: .titled)
        defer { window.close() }
        try await window.settle()
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(nodes(in: window.host).filter { $0.accessibilityRole?() == .button }.count, 1)
        if NSApp.isFullKeyboardAccessEnabled {
            window.window.recalculateKeyViewLoop()
            XCTAssertTrue(window.window.makeFirstResponder(window.host))
            window.window.selectNextKeyView(nil)
            let next = try XCTUnwrap(window.window.firstResponder as? NSView)
            XCTAssertFalse(next === window.host)
            XCTAssertTrue(window.host.bounds.contains(next.convert(next.bounds, to: window.host)))
            window.window.selectNextKeyView(nil)
            XCTAssertTrue(window.window.firstResponder === next)
        }
        XCTAssertEqual(opened, 0)
        try await press("Edit app link", .button, in: window)
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(fixture.feed.selections.isEmpty)
    }

    func testPausedStartupLoadsSplitBeforeEditingAndReturnDoesNotSaveAnUntouchedDraft() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = try fixture.store.save(PadPreferences(), replacing: fixture.store.load())
        fixture.monitor.setEditing(true)
        let window = OffscreenWindow(PadSettings(monitor: fixture.monitor, position: PreviewFixture.first),
                                     size: NSSize(width: 716, height: 510))
        defer { window.close() }

        try await window.settle()
        await fixture.monitor.loadPreferences()
        try await window.settle()
        let picker = try window.segmentedControl(named: "Separate")
        XCTAssertEqual(picker.label(forSegment: picker.selectedSegment), "Separate")
        try await window.keyEquivalent("\r", keyCode: 36)

        XCTAssertTrue(fixture.monitor.editing)
        XCTAssertEqual(try fixture.store.load().preferences.wideCaps, [])
    }

    func testDirtyDraftBlocksReloadAndEscapeDiscardsItAfterAnExternalChange() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = try fixture.store.save(PadPreferences(), replacing: fixture.store.load())
        await fixture.monitor.loadPreferences()
        fixture.monitor.openSettings()
        let window = OffscreenWindow(PadSettings(monitor: fixture.monitor, position: PreviewFixture.first),
                                     size: NSSize(width: 640, height: 440))
        defer { window.close() }

        try await window.pick("Merged")
        let revision = fixture.monitor.settingsRevision
        var externallyEdited = PadPreferences()
        externallyEdited.setWide(try XCTUnwrap(KeyPair(3, 4)), enabled: true)
        _ = try fixture.store.save(externallyEdited, replacing: fixture.store.load())
        try await window.keyEquivalent("r", keyCode: 15, modifiers: .command)
        XCTAssertEqual(fixture.monitor.settingsRevision, revision)
        XCTAssertTrue(fixture.monitor.preferences.caps.isEmpty)
        await fixture.monitor.loadPreferences()
        try await window.settle()

        let picker = try window.segmentedControl(named: "Merged")
        XCTAssertTrue(window.host.bounds.contains(picker.convert(picker.bounds, to: window.host)))
        XCTAssertFalse(picker.isEnabled)
        XCTAssertEqual(picker.label(forSegment: picker.selectedSegment), "Merged")
        try await window.keyEquivalent("\r", keyCode: 36)
        XCTAssertTrue(fixture.monitor.editing)
        XCTAssertEqual(try fixture.store.load().preferences, externallyEdited)

        try await window.keyEquivalent("\u{1b}", keyCode: 53)
        XCTAssertFalse(fixture.monitor.editing)
        XCTAssertEqual(try fixture.store.load().preferences, externallyEdited)
    }

    func testReturnSavesADirtyDraftFromTheLoadedRevision() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = try fixture.store.save(PadPreferences(), replacing: fixture.store.load())
        await fixture.monitor.loadPreferences()
        fixture.monitor.openSettings()
        let window = OffscreenWindow(PadSettings(monitor: fixture.monitor, position: PreviewFixture.first),
                                     size: NSSize(width: 716, height: 510))
        defer { window.close() }

        try await window.pick("Merged")
        try await submitSettings(.returnKey, in: window, monitor: fixture.monitor)
        XCTAssertFalse(fixture.monitor.editing)
        XCTAssertEqual(try fixture.store.load().preferences.caps, [KeyPair(11, 12)])
    }

    func testLayerChangeBlocksEditorAndDirectSaveUntilThePadReportsReady() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        let monitor = fixture.monitor
        await monitor.loadPreferences()
        monitor.start()
        fixture.connect(1)
        monitor.openSettings()
        var draft = SettingsDraft(monitor.preferences, revision: try XCTUnwrap(monitor.settingsRevision))
        draft.value = PadPreferences()
        let window = OffscreenWindow(SettingsEditor(monitor: monitor, draft: .constant(draft),
                                              position: PreviewFixture.first, key: nil, page: .layout),
                                     size: NSSize(width: 716, height: 510), style: .titled)
        defer { window.close() }

        monitor.receive(.activity(1, nil, 10, .changing(PreviewFixture.second), false))
        XCTAssertEqual(monitor.settingsSaveDecision(draft.value, revision: draft.revision).outcome, .blocked(.changingLayer))
        let savedDuringChange = await monitor.savePreferences(draft.value, revision: draft.revision)
        XCTAssertFalse(savedDuringChange)
        try await window.settle()
        try await window.keyEquivalent("\r", keyCode: 36)
        XCTAssertTrue(monitor.editing)
        XCTAssertFalse(try fixture.store.load().exists)

        monitor.receive(.activity(1, .layer(PreviewFixture.second), 20, .ready, false))
        XCTAssertTrue(monitor.settingsSaveDecision(draft.value, revision: draft.revision).canSave)
        try await window.settle()
        try await submitSettings(.returnKey, in: window, monitor: monitor)
        XCTAssertFalse(monitor.editing)
        XCTAssertEqual(try fixture.store.load().preferences, draft.value)
    }

    func testCleanReloadFromDeviceLightingAdoptsExternalLayoutAndLeavesSaveInactive() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.remove() }
        _ = try fixture.store.save(PadPreferences(), replacing: fixture.store.load())
        await fixture.monitor.loadPreferences()
        fixture.monitor.openSettings()
        let window = OffscreenWindow(PadSettings(monitor: fixture.monitor, position: PreviewFixture.first),
                                     size: NSSize(width: 716, height: 510))
        defer { window.close() }

        try await window.pick("Lighting")
        let oldRevision = fixture.monitor.settingsRevision
        let replacement = try fixture.store.save(.initial, replacing: fixture.store.load())
        try await window.keyEquivalent("r", keyCode: 15, modifiers: .command)
        XCTAssertNotEqual(fixture.monitor.settingsRevision, oldRevision)

        try await window.pick("Keycaps")
        let picker = try window.segmentedControl(named: "Merged")
        XCTAssertEqual(picker.label(forSegment: picker.selectedSegment), "Merged")
        try await window.keyEquivalent("\r", keyCode: 36)
        XCTAssertTrue(fixture.monitor.editing)
        XCTAssertEqual(try fixture.store.load(), replacement)

        try await window.pick("Separate")
        try await submitSettings(.returnKey, in: window, monitor: fixture.monitor)
        XCTAssertFalse(fixture.monitor.editing)
        XCTAssertTrue(try fixture.store.load().preferences.caps.isEmpty)
    }
}
