import CoreGraphics
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class PadContactTests: XCTestCase {
    func testReferenceLayoutMatchesPhysicalPositionsBeforeContactsAreMerged() async throws {
        try await PadBench.run(.usb, approval: .disabled, layoutRoot: PadBench.reference) { bench in
            let map = try XCTUnwrap(bench.monitor.session.layout)
            let profile = try XCTUnwrap(map.profiles.first)
            XCTAssertEqual(profile.count, 5)
            for (index, layer) in profile.enumerated() {
                let board = PadFirmware(layer: index + 1)
                for position in 1...13 {
                    guard let route = board.route(for: position) else { continue }
                    let found = try XCTUnwrap(layer.keys.dropFirst(position - 1).first)
                    // Keep actual identifiers and action details out of logs.
                    XCTAssertTrue(found.route == "SA_\(route)",
                                  "Reference mismatch on layer \(index + 1), switch \(position)")
                }
            }
        }
    }

    func testReusedHomeRouteCannotTriggerTheMicrophoneOrSelectAnAgent() async throws {
        try await PadBench.run(.bluetooth, layer: 1, layoutRoot: PadBench.reference) { bench in
            let pad = bench.device, monitor = bench.monitor
            XCTAssertEqual(pad.board.route(for: 1), 24)
            XCTAssertEqual(pad.board.route(for: 12), 24)
            for (i, key) in [1, 11, 12].enumerated() {
                await pad.contact(key, down: true, at: i * 1_000)
                await pad.contact(key, down: false, at: i * 1_000 + 720)
            }
            await pad.send(.layer(2), at: 3_000)
            XCTAssertEqual(pad.board.commands, [.status])
            XCTAssertTrue(bench.mac.events.isEmpty)
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
            XCTAssertTrue(monitor.feedback.indicators.isEmpty)
            // The same code is a valid mic contact on the target layer.
            await pad.contact(12, down: true, at: 4_000)
            try await bench.wait("red on the target layer") { pad.board.lights.count == 2 }
            await pad.send(.layer(1), at: 4_675)
            try await bench.wait("switching layers released and cleared the reused IDs") {
                pad.board.lights.isEmpty && bench.mac.events.count == 2
            }
            await pad.contact(12, down: false, at: 4_700)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
            XCTAssertTrue(monitor.feedback.indicators.isEmpty)
            XCTAssertEqual(monitor.outcomes.counts.interrupted, 1)
            XCTAssertTrue(pad.board.keyLights.isEmpty)
        }
    }

    func testReviewedAgentColorsSurviveMicAndTapAndClearOnLayerChange() async throws {
        for transport in [Transport.usb, .bluetooth] {
            try await PadBench.run(transport, options: .init(lighting: .agents), layoutRoot: PadBench.reference) { bench in
                let pad = bench.device, m = bench.monitor
                let scale = transport == .usb ? 1.0 : 0.25
                let done = PadFirmware.Light(color: 0x742bff, brightness: 0.95 * scale)
                let waiting = PadFirmware.Light(color: 0xffa518, brightness: 0.45 * scale)
                let red = PadFirmware.Light(color: 0xff0000, brightness: scale)
                let press = PadFirmware.Light(color: 0x19cbac, brightness: scale)
                let idle = [1: done, 2: waiting]
                try await bench.wait("two distinct agent colors") { pad.board.keyLights == idle }
                // Both contacts can arrive before the first light request returns.
                await pad.contact(11, down: true, at: 100)
                await pad.contact(12, down: true, at: 103)
                try await bench.wait("wide mic alongside the agent lights") {
                    pad.board.keyLights == [1: done, 2: waiting, 11: red, 12: red]
                }
                await pad.contact(12, down: false, at: 1_344)
                await pad.contact(11, down: false, at: 1_350)
                try await bench.wait("restored agents") { pad.board.keyLights == idle }
                XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
                await pad.contact(2, down: true, at: 2_000)
                try await bench.wait("only the held key changes") { pad.board.keyLights == [1: done, 2: press] }
                await pad.contact(2, down: false, at: 2_134)
                let dim = PadFirmware.Light(color: 0x20c873, brightness: 0.45 * scale)
                let bright = PadFirmware.Light(color: 0xffa518, brightness: 0.95 * scale)
                try await bench.wait("the new selection is brighter before the next poll", timeout: .seconds(2)) {
                    pad.board.keyLights == [1: dim, 2: bright] && m.outcomes.counts.foreground == 1
                }
                XCTAssertEqual(bench.mac.rex.requests, [PinnedFixture.two])
                await pad.send(.layer(3), at: 3_000)
                try await bench.wait("no agent lights carried to another layer") { pad.board.lights.isEmpty }
                XCTAssertTrue(m.feedback.indicators.isEmpty)
                XCTAssertEqual(m.session.completed, 2)
            }
        }
    }

    func testTwoDoneAgentsMoveTheVioletFocusLightWithTheWindowClosed() async throws {
        let mac = SimulatedMac()
        mac.virtualRex.secondPhase = .done
        try await PadBench.run(.bluetooth, options: .init(lighting: .agents), mac: mac) { bench in
            let pad = bench.device
            let bright = PadFirmware.Light(color: 0x742bff, brightness: 0.95 * 0.25)
            let dim = PadFirmware.Light(color: 0x20c873, brightness: 0.45 * 0.25)
            try await bench.wait("focused done agent is violet and the other done agent stays green") { pad.board.keyLights == [1: bright, 2: dim] }
            for (index, key) in [2, 1].enumerated() {
                let time = index * 1_000
                await pad.contact(key, down: true, at: time)
                await pad.contact(key, down: false, at: time + 181)
                try await bench.wait("selection follows the verified pane", timeout: .seconds(2)) {
                    pad.board.keyLights == [key: bright, 3 - key: dim]
                }
                XCTAssertEqual(mac.virtualRex.samples, index + 2, "One shared read per selection")
            }
            XCTAssertEqual(mac.rex.requests, [PinnedFixture.two, PinnedFixture.one])
            XCTAssertTrue(mac.events.isEmpty)
        }
    }

    func testExternalActivityRefreshesWithNoPadPressOrActivation() async throws {
        try await PadBench.run(.bluetooth, options: .init(lighting: .agents)) { bench in
            let mac = bench.mac, pad = bench.device
            try await bench.wait("initial two agent lights") { pad.board.keyLights.count == 2 }
            mac.virtualRex.selected = PinnedFixture.two
            mac.virtualRex.secondPhase = .running
            let done = PadFirmware.Light(color: 0x20c873, brightness: 0.45 * 0.25)
            let working = PadFirmware.Light(color: 0x4285ff, brightness: 0.95 * 0.25)
            try await bench.wait("Bluetooth refresh while the window is closed", timeout: .seconds(8)) {
                pad.board.keyLights == [1: done, 2: working]
            }
            XCTAssertEqual(mac.virtualRex.samples, 2)
            XCTAssertTrue(mac.rex.requests.isEmpty)
            XCTAssertTrue(mac.activations.isEmpty)
            XCTAssertTrue(mac.events.isEmpty)
            XCTAssertEqual(bench.monitor.session.completed, 0)
        }
    }

    func testDeniedPostingAfterReviewCannotStartTheShortcutOrShowRed() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let pad = bench.device
            bench.mac.access = false
            await pad.contact(11, down: true, at: 10)
            try await bench.wait("reported the missing permission") {
                bench.monitor.outcomes.counts.failures == 1
            }
            await pad.contact(11, down: false, at: 1_400)
            XCTAssertTrue(bench.mac.events.isEmpty)
            XCTAssertTrue(bench.monitor.feedback.indicators.isEmpty)
            XCTAssertEqual(pad.board.commands, [.status])
        }
    }
}
