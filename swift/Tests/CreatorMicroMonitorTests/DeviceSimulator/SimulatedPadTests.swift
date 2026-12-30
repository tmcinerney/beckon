import CoreGraphics
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class SimulatedPadTests: XCTestCase {
    func testSplitCapOnlyUsesTheBoundSwitchAndItsOwnLED() async throws {
        try await PadBench.run(.bluetooth, options: .init(splitMic: true), layoutRoot: PadBench.reference) { bench in
            let pad = bench.device, m = bench.monitor
            await pad.contact(12, down: true, at: 10)
            await pad.contact(12, down: false, at: 1_210)
            XCTAssertTrue(bench.mac.events.isEmpty)
            XCTAssertEqual(pad.board.commands, [.status])
            await pad.contact(11, down: true, at: 2_000)
            try await bench.wait("left mic accepted") { m.outcomes.lastUpdate?.report.status == .accepted }
            let red = PadFirmware.Light(color: 0xff0000, brightness: 0.25)
            XCTAssertEqual(pad.board.keyLights, [11: red])
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
            await pad.contact(11, down: false, at: 3_200)
            try await bench.wait("left mic restored") { m.outcomes.lastRestore?.report.status == .accepted }
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(pad.board.commands, [.status, .keys([23], red), .keys([23], nil)])
            XCTAssertTrue(pad.board.lights.isEmpty)
            for number in [11, 12] {
                XCTAssertEqual(m.session.counts[.init(position: Fixture.second, number: number)], 1)
            }
        }
    }

    func testChatterInsideTwentyMillisecondsCannotStartOrEndTheSameMicTwice() async throws {
        try await PadBench.run(.bluetooth, layoutRoot: PadBench.reference) { bench in
            let m = bench.monitor, pad = bench.device
            await pad.contact(12, down: true, at: 30)
            try await bench.wait("painted") { m.outcomes.lastUpdate?.report.status == .accepted }
            await pad.contact(12, down: true, at: 38)
            await pad.contact(12, down: true, at: 49)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
            await pad.contact(12, down: false, at: 930)
            await pad.contact(12, down: false, at: 933)
            try await bench.wait("restored") { m.outcomes.lastRestore?.report.status == .accepted }
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(m.session.completed, 1)
            XCTAssertEqual(m.session.durations[.init(position: Fixture.second, number: 11)], 900)
            XCTAssertEqual(pad.board.commands.count, 3)
            XCTAssertTrue(pad.board.lights.isEmpty)
        }
    }

    func testRepeatedDownOutsideChatterWindowReleasesOnceUntilTheSwitchIsUp() async throws {
        try await PadBench.run(.bluetooth, layoutRoot: PadBench.reference) { bench in
            let m = bench.monitor, pad = bench.device
            await pad.contact(12, down: true, at: 30)
            try await bench.wait("painted") { m.outcomes.lastUpdate?.report.status == .accepted }
            await pad.contact(12, down: true, at: 49)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
            // This could be a missing up. An earlier repeat must never extend
            // the 20 ms window or rearm dictation on the next repeat.
            await pad.contact(12, down: true, at: 50)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp],
                           "Protective release cannot wait for the device to acknowledge a clear")
            XCTAssertEqual(m.outcomes.counts.interrupted, 1)
            try await bench.wait("protective release") { m.outcomes.lastRestore?.report.status == .accepted }
            XCTAssertTrue(m.session.keyHeld)
            XCTAssertTrue(pad.board.lights.isEmpty)
            await pad.contact(12, down: true, at: 80)
            await pad.contact(12, down: false, at: 930)
            XCTAssertEqual(bench.mac.events.count, 2)
            XCTAssertEqual(m.session.completed, 1)
            XCTAssertFalse(m.session.keyHeld)
        }
    }

    func testWideMicrophoneThroughBothTransportsAndSwitchOrders() async throws {
        for transport in [Transport.usb, .bluetooth] {
            for (first, second) in [(11, 12), (12, 11)] {
                try await PadBench.run(transport, layoutRoot: PadBench.reference) { bench in
                    let pad = bench.device, monitor = bench.monitor
                    // One attended Bluetooth press started on the right and
                    // lasted 4.23 s. Timing of the other contact is synthetic.
                    let duration = transport == .bluetooth && first == 12 ? 4_230 : 1_115
                    let red = PadFirmware.Light(color: 0xff0000, brightness: transport == .usb ? 1 : 0.25)
                    await pad.contact(first, down: true, at: 100)
                    try await bench.wait("both LEDs and the shortcut down") {
                        monitor.outcomes.lastUpdate?.report.status == .accepted
                    }
                    XCTAssertEqual(pad.board.keyLights, [11: red, 12: red])
                    XCTAssertEqual(monitor.feedback.indicators, [.init(position: Fixture.second, number: 11): .shortcut])
                    await pad.contact(second, down: true, at: 127)
                    await pad.contact(first, down: false, at: 100 + duration - 302)
                    XCTAssertTrue(monitor.session.keyHeld)
                    XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
                    XCTAssertEqual(pad.board.keyLights, [11: red, 12: red])
                    await pad.contact(second, down: false, at: 100 + duration)
                    try await bench.wait("final release restored both LEDs") {
                        monitor.outcomes.lastRestore?.report.status == .accepted
                    }
                    XCTAssertTrue(monitor.feedback.indicators.isEmpty)
                    XCTAssertEqual(monitor.session.completed, 1)
                    XCTAssertEqual(monitor.session.durations[.init(position: Fixture.second, number: 11)], duration)
                    XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
                    for event in bench.mac.events {
                        XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 2)
                        XCTAssertEqual(event.flags, [.maskCommand, .maskControl, .maskAlternate])
                    }
                    XCTAssertTrue(bench.mac.rex.requests.isEmpty)
                    XCTAssertEqual(pad.board.commands, [.status, .keys([23, 24], red), .keys([23, 24], nil)])
                    XCTAssertTrue(pad.board.lights.isEmpty)
                }
            }
        }
    }
}
