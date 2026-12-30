import AppKit
import os
import XCTest
@testable import CreatorMicroMonitor

/// These tests run only in the temporary package prepared by check-pad.
/// The real VoiceInk monitor consumes the CGEvents Beckon would submit.
@MainActor
final class VoiceInkReceiverTests: XCTestCase {
    private typealias Mode = RecordingShortcutManager.Mode
    private enum Scenario { case normal, quick, slow, hidden, unplug }

    private final class Recorder {
        var state: RecordingState = .idle
        var visible = false
        var held = false
        var log = [String]()
        var downs = [TimeInterval]()
        var ups = [TimeInterval]()

        func toggle(_ scenario: Scenario) {
            log.append(visible ? "stop" : "start")
            state = visible ? .idle : (scenario == .slow || scenario == .hidden ? .starting : .recording)
            visible = !visible && scenario != .hidden
        }
    }

    func testPTTWithBothSupportedChordsAndTwoOverlappingSwitches() async throws {
        try await exercise(.pushToTalk)
        try await exercise(.pushToTalk, secondary: true)
    }

    func testPTTOnDetachDeliversARealReleaseToTheMonitor() async throws {
        try await exercise(.pushToTalk, scenario: .unplug)
    }

    func testPTTWithSlowEngineDistinguishesVisibleAndHiddenPanel() async throws {
        try await exercise(.pushToTalk, scenario: .slow)
        try await exercise(.pushToTalk, scenario: .hidden)
    }

    func testDefaultHybridDistinguishesHoldTapAndEngineStillStarting() async throws {
        try await exercise(.hybrid)
        try await exercise(.hybrid, secondary: true)
        try await exercise(.hybrid, scenario: .quick)
        try await exercise(.hybrid, scenario: .slow)
    }

    func testToggleAndDoubleTapLeaveModeDecisionsToTheReceiver() async throws {
        for secondary in [false, true] {
            try await exercise(.toggle, secondary: secondary)
            try await exercise(.doubleTap, secondary: secondary)
        }
    }

    private func exercise(_ mode: Mode, secondary: Bool = false, scenario: Scenario = .normal) async throws {
        let action: ShortcutAction = secondary ? .secondaryRecording : .primaryRecording
        let slot = secondary ? "secondaryRecording" : "primaryRecording"
        let flags: NSEvent.ModifierFlags = secondary ? [.control, .shift, .command] : [.control, .option, .command]
        let shortcut = Shortcut.key(keyCode: 2, modifierFlags: flags)
        let mac = SimulatedMac()
        // Only the receiving app knows its mode. Beckon sends one explicit shortcut pair.
        mac.alternateShortcut = secondary
        let context = "\(mode.rawValue) \(slot) \(scenario)"
        let recorder = Recorder()
        let handler = RecordingShortcutModeHandler(
            canHandleShortcutAction: { true }, isRecorderVisible: { recorder.visible },
            recordingState: { recorder.state }, isShortcutHeld: { _ in recorder.held },
            finishHeldRecording: { recorder.log.append("finish") },
            toggleRecorderPanel: { _ in recorder.toggle(scenario) },
            cancelRecording: { recorder.log.append("cancel") })
        let tap = InMemoryTap()
        let down = OSAllocatedUnfairLock(initialState: false)
        let monitor = ShortcutMonitor(
            owner: "fixture", makeEventTap: { tap.install($0, $1) },
            isKeyDown: { _ in down.withLock { $0 } }, isShortcutPressed: { _ in down.withLock { $0 } },
            heldRecordingShortcut: { handler.heldRecordingShortcut },
            allowsInput: { true }, allowsDispatch: { true }, workspaceNotificationCenter: NotificationCenter())
        ShortcutStore.value = shortcut
        defer {
            monitor.stop()
            ShortcutStore.value = nil
        }
        let started = monitor.start(shortcuts: [action: shortcut], interruptibleActions: [action],
            onShortcutDown: { received, time in
                XCTAssertEqual(received, action)
                recorder.held = true
                await handler.handleShortcutDown(action: received, eventTime: time, mode: mode)
                recorder.downs.append(time)
            }, onShortcutUp: { received, time in
                XCTAssertEqual(received, action)
                recorder.held = false
                await handler.handleShortcutUp(action: received, eventTime: time, mode: mode)
                recorder.ups.append(time)
            }, onShortcutInterrupted: { received, time in
                await handler.handleInterruption(action: received, pressedAt: time)
            })
        XCTAssertTrue(started)
        mac.receiveEvent = { event in
            let isDown = event.type == .keyDown
            down.withLock { $0 = isDown }
            XCTAssertTrue(tap.deliver(event), context)
        }

        try await PadBench.run(secondary ? .usb : .bluetooth, layoutRoot: PadBench.reference, mac: mac) { bench in
            let pad = bench.device
            @MainActor func press(_ length: Int) async throws {
                let count = recorder.downs.count + 1
                let start = count * 1_000
                await pad.contact(12, down: true, at: start)
                await pad.contact(11, down: true, at: start + 4)
                try await bench.wait("VoiceInk down and red LEDs · \(context)") {
                    recorder.downs.count == count && pad.board.keyLights.count == 2
                }
                XCTAssertEqual(Set(pad.board.keyLights.values.map(\.color)), [0xff0000])
                // VoiceInk uses the time on the generated CGEvents, not the
                // synthetic HID timestamps. Hold for a real interval here.
                try await Task.sleep(for: .milliseconds(length))
                if scenario == .unplug {
                    await pad.send(.detach, at: start + length)
                } else {
                    await pad.contact(11, down: false, at: start + length - 4)
                    await pad.contact(12, down: false, at: start + length)
                }
                try await bench.wait("VoiceInk up and local release · \(context)") {
                    recorder.ups.count == count && (scenario == .unplug || pad.board.lights.isEmpty)
                }
                XCTAssertEqual(mac.events.count, count * 2)
                XCTAssertFalse(recorder.held)
                XCTAssertTrue(bench.monitor.feedback.indicators.isEmpty)
            }

            // Wall-clock counterpart of the observed 4.23 s Bluetooth hold.
            // We know the leading switch and total duration, not both edges.
            let recordedHold = mode == .pushToTalk && scenario == .normal && !secondary
            let longHybrid = mode == .hybrid && scenario != .quick
            let duration = recordedHold ? 4_230 : longHybrid ? 620 : 100
            try await press(duration)
            var expected = ["start", "stop"]
            switch mode {
            case .pushToTalk:
                if scenario == .hidden { expected = ["start"] }
            case .hybrid:
                if scenario == .slow || scenario == .quick { expected = ["start"] }
            case .toggle:
                XCTAssertEqual(recorder.log, ["start"])
                try await press(100)
            case .doubleTap:
                XCTAssertTrue(recorder.log.isEmpty)
                try await press(100)
                XCTAssertEqual(recorder.log, ["start"])
                try await Task.sleep(for: .milliseconds(800))
                try await press(100)
            }
            let elapsed = try XCTUnwrap(recorder.ups.first) - XCTUnwrap(recorder.downs.first)
            XCTAssertGreaterThanOrEqual(elapsed, Double(duration) / 1_000 - 0.01, context)
            if duration == 100 { XCTAssertLessThan(elapsed, 0.5, context) }
            XCTAssertEqual(recorder.log, expected, context)
            XCTAssertEqual(recorder.ups.count, recorder.downs.count)
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
            let summary = recorder.log.joined(separator: " → ")
            print("VoiceInk · \(context) · \(recorder.downs.count) pair(s) · \(Int(elapsed * 1_000)) ms · \(summary)")
        }
    }
}
