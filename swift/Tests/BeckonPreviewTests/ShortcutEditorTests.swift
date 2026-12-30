import AppActivation
import AppKit
import BeckonActions
import SwiftUI
import XCTest

@testable import BeckonPreview

@MainActor
final class ShortcutEditorTests: XCTestCase {
    func testGlobalShortcutDraftCanBeRecordedWithoutAnyApplicationInstalled() async throws {
        var choices = [ActionChoice]()
        let window = OffscreenWindow(ShortcutEditor(apps: [], assign: { choices.append($0) }, close: {})
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.accessibilityEnabled, true),
                                    size: .init(width: 390, height: 340), style: .titled)
        defer { window.close() }
        try await window.settle()
        let scope = try XCTUnwrap(window.controls(NSSegmentedControl.self).first)
        scope.selectedSegment = 1
        XCTAssertTrue(scope.sendAction(try XCTUnwrap(scope.action), to: try XCTUnwrap(scope.target)))
        try await window.settle()
        let capture = try XCTUnwrap(window.controls(ShortcutCaptureControl.self).first)
        XCTAssertTrue(capture.isEnabled)
        capture.performClick(nil)
        let shortcut = try event(keyCode: 2, characters: "d", modifiers: [.command, .control, .option],
                                 window: window.window)
        XCTAssertTrue(capture.performKeyEquivalent(with: shortcut))
        try await window.settle()
        XCTAssertTrue(choices.isEmpty)
        try window.captureFixture("Global-shortcut")
        XCTAssertEqual(try button("Assign to Draft", in: window.host).accessibilityPerformPress?(), true)
        let saved = try XCTUnwrap(choices.first)
        XCTAssertEqual(saved.trigger, .hold)
        XCTAssertEqual(saved.id.action, HeldShortcutActions.actionID)
        XCTAssertEqual(saved.id.parameters, ["shortcut": "⌃⌥⌘D"])
    }

    func testOffscreenRecorderReviewsCommandOneAndOnlyAssignsOnConfirmation() async throws {
        var assigned = [ActionChoice]()
        var closed = false
        let app = application("Editor")
        let window = OffscreenWindow(ShortcutEditor(apps: [app], assign: { assigned.append($0) }, close: { closed = true })
            .environment(\.accessibilityEnabled, true), size: .init(width: 390, height: 390), style: .titled)
        defer { window.close() }
        try await window.settle()

        let picker = try XCTUnwrap(window.controls(NSPopUpButton.self).first)
        let capture = try XCTUnwrap(window.controls(ShortcutCaptureControl.self).first)
        XCTAssertEqual(picker.indexOfSelectedItem, 0)
        XCTAssertFalse(capture.isEnabled)
        XCTAssertEqual(try button("Assign to Draft", in: window.host).isAccessibilityEnabled?(), false)

        try await choose(1, using: picker, in: window)
        XCTAssertTrue(capture.isEnabled)
        let commandOne = try event(keyCode: 18, characters: "1", modifiers: .command, window: window.window)
        XCTAssertFalse(capture.performKeyEquivalent(with: commandOne), "Idle recorder must leave key equivalents alone.")
        capture.performClick(nil)
        XCTAssertTrue(capture.isRecording)
        XCTAssertTrue(window.window.firstResponder === capture)

        let nakedKey = try event(keyCode: 18, characters: "1", modifiers: [], window: window.window)
        capture.keyDown(with: nakedKey)
        XCTAssertTrue(capture.isRecording)
        let quit = try event(keyCode: 12, characters: "q", modifiers: .command, window: window.window)
        XCTAssertTrue(window.window.performKeyEquivalent(with: quit), "Consume unsupported shortcuts while recording.")
        XCTAssertTrue(capture.isRecording)
        XCTAssertTrue(assigned.isEmpty)

        XCTAssertTrue(window.window.performKeyEquivalent(with: commandOne), "Capture Command+1 before unrelated menu actions.")
        try await window.settle()
        XCTAssertFalse(capture.isRecording)
        XCTAssertTrue(assigned.isEmpty)
        let review = try button("Assign to Draft", in: window.host)
        XCTAssertEqual(review.isAccessibilityEnabled?(), true)
        XCTAssertEqual(review.accessibilityPerformPress?(), true)
        XCTAssertTrue(closed)

        let result = try XCTUnwrap(assigned.first)
        XCTAssertEqual(assigned.count, 1)
        XCTAssertEqual(ShortcutActions.app(for: result.id), app.id)
        XCTAssertEqual(result.id.action, ShortcutActions.actionID)
        XCTAssertEqual(result.detail, "⌘1")
        XCTAssertEqual(result.trigger, .tap)
    }

    func testChangingTheTargetOrLeavingTheWindowDropsRecordingWithoutAssignment() async throws {
        var assigned = false
        let window = OffscreenWindow(ShortcutEditor(apps: [application("Editor"), application("Notes")],
                                                     assign: { _ in assigned = true }, close: {})
            .environment(\.accessibilityEnabled, true), size: .init(width: 390, height: 390), style: .titled)
        defer { window.close() }
        try await window.settle()
        let picker = try XCTUnwrap(window.controls(NSPopUpButton.self).first)
        let capture = try XCTUnwrap(window.controls(ShortcutCaptureControl.self).first)
        try await choose(1, using: picker, in: window)
        capture.performClick(nil)
        let commandOne = try event(keyCode: 18, characters: "1", modifiers: .command, window: window.window)
        XCTAssertTrue(window.window.performKeyEquivalent(with: commandOne))
        try await window.settle()
        XCTAssertEqual(try button("Assign to Draft", in: window.host).isAccessibilityEnabled?(), true)

        try await choose(2, using: picker, in: window)
        XCTAssertEqual(try button("Assign to Draft", in: window.host).isAccessibilityEnabled?(), false)
        capture.performClick(nil)
        XCTAssertTrue(capture.isRecording)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window.window)
        XCTAssertFalse(capture.isRecording)
        XCTAssertFalse(capture.performKeyEquivalent(with: commandOne))
        try await window.settle()
        XCTAssertFalse(assigned)
    }

    private func application(_ name: String) -> ActionChoice {
        let bundle = "fixture.\(name.lowercased())"
        let app = ActionReference(action: FocusAppActions.actionID,
                                  parameters: ["bundleID": bundle, "path": "/Applications/\(name).app"])
        return AvailableAction(id: app, detail: bundle, state: "", help: "") {
            XCTFail("The editor must not execute its discovered app action.")
            return .focused
        }.choice
    }

    private func choose(_ index: Int, using picker: NSPopUpButton, in window: OffscreenWindow<some View>) async throws {
        picker.selectItem(at: index)
        XCTAssertTrue(picker.sendAction(try XCTUnwrap(picker.action), to: try XCTUnwrap(picker.target)))
        try await window.settle()
    }

    private func event(keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags,
                       window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    private func button(_ label: String, in host: NSView) throws -> AnyObject {
        let buttons = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }.filter {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label
        }
        XCTAssertEqual(buttons.count, 1, label)
        return try XCTUnwrap(buttons.first, label)
    }
}
