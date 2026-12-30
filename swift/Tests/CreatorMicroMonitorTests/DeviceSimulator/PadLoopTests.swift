import CoreGraphics
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class PadLoopTests: XCTestCase {
    func testUserSelectedWideKeyPulseRunsThroughThePadQueueOnBothTransports() async throws {
        let style = BindingLight(color: 0x8f39f1, effect: .pulse, brightness: 0.8, speed: 0.65)
        for transport: Transport in [.bluetooth, .usb] {
            try await PadBench.run(transport, options: .init(lighting: .presses, micLight: style)) { bench in
                let pad = bench.device
                let color = PadFirmware.Light(color: 0x8f39f1, brightness: transport == .bluetooth ? 0.2 : 0.8,
                                              effect: 6, speed: 0.65)
                await pad.contact(11, down: true, at: 300)
                await pad.contact(12, down: true, at: 305)
                try await bench.wait("both switches show the configured pulse") {
                    pad.board.keyLights == [11: color, 12: color]
                }
                await pad.contact(11, down: false, at: 1_100)
                XCTAssertEqual(pad.board.keyLights, [11: color, 12: color])
                await pad.contact(12, down: false, at: 1_200)
                try await bench.wait("the original lights return") { pad.board.keyLights.isEmpty }
                XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
                XCTAssertEqual(bench.monitor.session.completed, 1)
            }
        }
    }

    func testBluetoothAgentSwitchesThenOneWideMicPressInAnUnlinkedEditor() async throws {
        let mac = SimulatedMac()
        try await PadBench.run(.bluetooth, layer: 3, approval: .disabled,
                               options: .init(linking: true), mac: mac) { bench in
            let monitor = bench.monitor, pad = bench.device
            mac.access = false
            let partial = try await monitor.prepareBindings()
            XCTAssertEqual(partial.count, 2)
            XCTAssertFalse(partial.canRemember)
            mac.access = true
            let review = try await monitor.prepareBindings()
            XCTAssertEqual(review.count, 3)
            let enabled = await monitor.enableBindings(review, includeLayerSettings: true)
            XCTAssertTrue(enabled)

            await monitor.focused(SimulatedMac.app(4))?.value
            try await bench.wait("frontmost app selects layer 4") { monitor.session.active?.layer == 4 }
            for (step, layer) in [5, 1, 2].enumerated() {
                await pad.send(.layer(layer), at: 500 + step * 150)
            }
            try await bench.wait("settled on the agent app") { monitor.appFocusResult == .focused("Sample 2") }
            await monitor.focused(SimulatedMac.app(2))?.value
            for (index, key) in [2, 1].enumerated() {
                let start = 2_000 + index * 4_000
                await pad.contact(key, down: true, at: start)
                await pad.contact(key, down: false, at: start + 134)
                try await bench.wait("agent selected and press feedback cleared") {
                    monitor.outcomes.counts.foreground == index + 1 && pad.board.lights.isEmpty
                }
            }
            XCTAssertEqual(mac.rex.requests, [PinnedFixture.two, PinnedFixture.one])

            // An unlinked destination must keep the current layer and the editor's focus.
            let editor = SimulatedMac.app(9)
            mac.foreground.withLock { $0 = editor }
            await monitor.focused(editor)?.value
            XCTAssertEqual(pad.board.layer, 2)
            await pad.contact(12, down: true, at: 8_000)
            await pad.contact(11, down: true, at: 8_004)
            let red = PadFirmware.Light(color: 0xff0000, brightness: 0.25)
            try await bench.wait("both mic LEDs accepted on Bluetooth") {
                monitor.outcomes.lastUpdate?.report == .init(restoring: false, count: 2, status: .accepted)
            }
            XCTAssertEqual(pad.board.keyLights, [11: red, 12: red])
            await pad.contact(12, down: false, at: 9_990)
            XCTAssertEqual(mac.events.map(\.type), [.keyDown])
            XCTAssertEqual(pad.board.keyLights, [11: red, 12: red])
            await pad.contact(11, down: false, at: 10_000)
            try await bench.wait("mic release and restoration") {
                monitor.outcomes.lastRestore?.report == .init(restoring: true, count: 2, status: .accepted)
            }
            XCTAssertEqual(mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(monitor.session.completed, 3)
            XCTAssertEqual(monitor.outcomes.counts.holds, 1)
            XCTAssertEqual(monitor.outcomes.counts.releases, 1)
            XCTAssertEqual(monitor.outcomes.counts.failures, 0)
            XCTAssertTrue(pad.board.lights.isEmpty)
            XCTAssertNil(pad.board.preset)
            XCTAssertEqual(mac.activations, [SimulatedMac.app(2)])
            XCTAssertEqual(mac.foreground.withLock { $0 }, editor)
        }
    }

    func testLayerReadbackChecksTheDeviceAndNeverRetriesASelection() async throws {
        for applied in [true, false] {
            try await PadBench.run(.bluetooth, options: .init(linking: true)) { bench in
                let monitor = bench.monitor, pad = bench.device
                pad.fault(applied ? .acknowledgeOnly : .acknowledgeWithoutApplying)
                monitor.selectLayer(.init(profile: 0, layer: 3))
                try await bench.wait("one readback after an acknowledgement without a notification") {
                    pad.board.commands.count == 3 && monitor.session.control.selectable
                }
                XCTAssertEqual(pad.board.commands, [.status, .select(3), .status])
                XCTAssertEqual(pad.board.layer, applied ? 3 : 2)
                XCTAssertEqual(monitor.session.active?.layer, pad.board.layer)
                XCTAssertEqual(monitor.session.control, applied ? .ready : .different)
                XCTAssertTrue(bench.mac.activations.isEmpty)
            }
        }
    }

    func testFocusFollowsOnlyTheLastSensorStepAndDoesNotEcho() async throws {
        try await PadBench.run(.bluetooth, layer: 1, options: .init(linking: true, glow: .dim)) { bench in
            let monitor = bench.monitor, pad = bench.device, mac = bench.mac
            // Include multiple running apps as well as a closed app and Home.
            for (index, position) in [2, 3, 4, 5, 1].enumerated() {
                await pad.send(.layer(position), at: 50 * index)
            }
            let finalStep = ContinuousClock.now
            await pad.send(.layer(2), at: 250)
            XCTAssertTrue(mac.activations.isEmpty)
            try await bench.wait("settled layer and its lighting") {
                monitor.appFocusResult == .focused("Sample 2") && monitor.glowStatus == .accepted
            }
            XCTAssertEqual(mac.activations, [SimulatedMac.app(2)])
            let activated = try XCTUnwrap(mac.activatedAt)
            XCTAssertGreaterThanOrEqual(finalStep.duration(to: activated), .milliseconds(550),
                                        "The standard 600 ms focus delay should start at the last step")
            XCTAssertEqual(pad.board.commands.count, 2, "Only startup and the final preset")
            XCTAssertEqual(pad.board.preset?.underglow.color, 0xcc0021)
            XCTAssertEqual(pad.board.preset?.underglow.brightness, 0.25)
            XCTAssertEqual(pad.board.preset?.backlight.brightness, 0.12)
            XCTAssertNil(monitor.focused(SimulatedMac.app(2)))

            // The opposite direction should select the layer, then stop.
            let other = SimulatedMac.app(4)
            mac.foreground.withLock { $0 = other }
            await monitor.focused(other)?.value
            try await bench.wait("app-triggered selection and the new preset") {
                monitor.session.active?.layer == 4 && monitor.glowStatus == .accepted
            }
            XCTAssertEqual(pad.board.layer, 4)
            XCTAssertEqual(pad.board.preset?.underglow.color, 0xcc0023)
            XCTAssertEqual(pad.board.commands.count, 4)
            XCTAssertEqual(pad.board.commands.dropFirst(2).first, .select(4))
            XCTAssertEqual(mac.activations, [SimulatedMac.app(2)])
            XCTAssertFalse(pad.board.incomplete)
        }
    }

    func testClosedAppBrowseAndRejectedSelectionCannotTakeFocus() async throws {
        try await PadBench.run(.usb, options: .init(linking: true)) { bench in
            let pad = bench.device, monitor = bench.monitor
            await pad.send(.layer(5), at: 1)
            try await bench.wait("app is closed") { monitor.appFocusResult == .closed("Sample 5") }
            monitor.setBrowsing(true)
            monitor.browse(Fixture.second)
            monitor.selectLayer(Fixture.second)
            XCTAssertEqual(monitor.session.active?.layer, 5)
            XCTAssertEqual(monitor.displayedPosition, Fixture.second)
            monitor.setBrowsing(false)
            XCTAssertEqual(monitor.displayedPosition.layer, 5)
            XCTAssertEqual(pad.board.commands, [.status])
            pad.fault(.refuse)
            monitor.selectLayer(Fixture.second)
            try await bench.wait("rejected selection") { monitor.session.control == .rejected }
            XCTAssertEqual(monitor.session.active?.layer, 5)
            XCTAssertEqual(pad.board.layer, 5)
            XCTAssertEqual(pad.board.commands, [.status, .select(2)])
            XCTAssertTrue(bench.mac.activations.isEmpty)
        }
    }
}
