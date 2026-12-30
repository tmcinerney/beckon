import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class PadAgentEntryTests: XCTestCase {
    private let focused = PadFirmware.Light(color: 0x742bff, brightness: 0.95 * 0.25)
    private let done = PadFirmware.Light(color: 0x20c873, brightness: 0.45 * 0.25)

    func testBluetoothAgentLayerRecoversOneLostSensorPaintWithoutAPress() async throws {
        try await PadBench.run(.bluetooth, layer: 4, options: .init(lighting: .agents)) { bench in
            let pad = bench.device
            pad.loseNextPaints(1)
            await pad.send(.layer(2), at: 100)
            let waiting = PadFirmware.Light(color: 0xffa518, brightness: 0.45 * 0.25)
            try await bench.wait("Both bound keys are visible after sensor entry", timeout: .seconds(2)) {
                pad.board.keyLights == [1: self.focused, 2: waiting]
            }
            XCTAssertEqual(pad.board.commands, [
                .status, .keys([17], self.focused), .keys([18], waiting), .keys([17], self.focused)
            ], "The acknowledged key must not be sent again")
            self.assertNoActions(bench)
        }
    }

    func testBluetoothAgentLayerChecksAgainWhenFirstStatusIsMissing() async throws {
        try await dockEntry(emptySamples: 1)
    }

    func testBluetoothAgentLayerLeavesTimeForTheNewLightingPreset() async throws {
        try await dockEntry(preset: .milliseconds(160))
    }

    func testBluetoothAgentLayerRecoversLostEntryPaintsWithoutAPress() async throws {
        try await dockEntry(lostPaints: 2)
    }

    func testBluetoothAgentLayerLightsBothKeysBeforeAnyPress() async throws {
        try await dockEntry(checkReentry: true)
    }

    func testBluetoothWaitsForFirstAgentReplyBeforeSendingNextColour() async throws {
        try await PadBench.run(.bluetooth, layer: 4, options: .init(lighting: .agents, linking: true)) { bench in
            let pad = bench.device
            let app = SimulatedMac.app(2)
            bench.mac.foreground.withLock { $0 = app }
            await bench.monitor.focused(app)?.value
            try await bench.wait("Linked layer before first agent sample") {
                bench.monitor.session.active?.layer == 2 && bench.monitor.session.control == .ready
            }
            pad.fault(.delayReply)
            try await bench.wait("First colour sent") { pad.board.keyLights[1] == self.focused }
            try await Task.sleep(for: .milliseconds(140))
            XCTAssertEqual(pad.board.keyLights, [1: self.focused], "Overlapped outstanding Bluetooth commands")
            await pad.send(.deliverLate, at: 450)
            try await bench.wait("Second colour after the first reply") {
                pad.board.keyLights.count == 2 && bench.monitor.outcomes.lastUpdate?.report.status == .accepted
            }
            XCTAssertEqual(pad.board.commands.count, 4)
            self.assertNoActions(bench)
        }
    }

    func testIdleAndDoneOnADeviceWithBacklightOffStillRequestBothLights() async throws {
        let mac = SimulatedMac()
        mac.virtualRex.firstPhase = .idle
        mac.virtualRex.secondPhase = .done
        let options = PadBench.Options(lighting: .agents, linking: true, agentBacklightOff: true)
        try await PadBench.run(.bluetooth, layer: 4, approval: .remember, options: options,
                               layoutRoot: PadBench.reference, mac: mac) { bench in
            let monitor = bench.monitor
            let layout = try XCTUnwrap(monitor.session.layout)
            let links = LayerAppLinks(layout, profile: 0, preferences: monitor.preferences)
            let link = try XCTUnwrap(links.app(at: Fixture.second))
            let app = FocusIdentity(bundleID: link.bundleID, path: link.path, pid: 102)
            if try PadBench.reference == nil {
                XCTAssertEqual(layout[Fixture.second]?.lighting.backlight, .off)
            }
            monitor.feedback.setVisible(true, on: monitor)
            mac.foreground.withLock { $0 = app }
            await monitor.focused(app)?.value
            try await bench.wait("Both colours sent from a live layer without a physical press", timeout: .seconds(2)) {
                bench.device.board.keyLights == [1: self.focused, 2: self.done] &&
                    monitor.outcomes.lastUpdate?.report.status == .accepted
            }
            XCTAssertNil(bench.device.board.preset)
            XCTAssertEqual(bench.device.board.commands, [
                .status, .select(2), .keys([17], self.focused), .keys([18], self.done)
            ])
            self.assertNoActions(bench)
        }
    }

    func testIdleBluetoothLightsCanAcknowledgeBothColoursBeforeOneTapRevealsTheOtherKey() async throws {
        let mac = SimulatedMac()
        mac.virtualRex.firstPhase = .idle
        mac.virtualRex.secondPhase = .done
        let options = PadBench.Options(lighting: .agents, linking: true, agentBacklightOff: true)
        try await PadBench.run(.bluetooth, layer: 4, approval: .remember, options: options, mac: mac) { bench in
            let monitor = bench.monitor, pad = bench.device
            let app = SimulatedMac.app(2)
            pad.simulateIdleLights()
            mac.foreground.withLock { $0 = app }
            await monitor.focused(app)?.value
            try await bench.wait("The pad acknowledged both colours while dark") {
                monitor.outcomes.agentLights?.statuses == [1: .accepted, 2: .accepted]
            }
            XCTAssertEqual(pad.board.lights, [17: self.focused, 18: self.done])
            XCTAssertTrue(pad.board.keyLights.isEmpty)
            XCTAssertFalse(pad.board.deviceRingVisible)
            XCTAssertEqual(pad.board.commands, [.status, .select(2), .keys([17], self.focused), .keys([18], self.done)])
            self.assertNoActions(bench)

            await pad.contact(1, down: true, at: 1_000)
            XCTAssertEqual(pad.board.keyLights[2], self.done)
            XCTAssertTrue(pad.board.deviceRingVisible)
            await pad.contact(1, down: false, at: 1_181)
            try await bench.wait("One tap completes with both status colours visible") {
                monitor.outcomes.counts.foreground == 1 && pad.board.keyLights == [1: self.focused, 2: self.done]
            }
            XCTAssertEqual(monitor.session.completed, 1)
            XCTAssertEqual(mac.rex.requests, [PinnedFixture.one])
            XCTAssertTrue(mac.events.isEmpty)
            XCTAssertNil(pad.board.preset)
            XCTAssertEqual(pad.board.commands.filter {
                if case .keys(let ids, _) = $0 { return ids.contains(18) }
                return false
            }, [.keys([18], self.done)], "Waking the pad must not require repainting the untouched key")
        }
    }

    func testBluetoothReconnectLetsTheActivePresetSettleBeforePainting() async throws {
        let mac = SimulatedMac()
        mac.virtualRex.firstPhase = .idle
        mac.virtualRex.secondPhase = .done
        try await PadBench.run(.bluetooth, layer: 4, approval: .remember,
                               options: .init(lighting: .agents), mac: mac) { bench in
            let monitor = bench.monitor, pad = bench.device
            await pad.send(.detach, at: 1_000)
            // The device changes layer while Beckon has no active handle.
            await pad.send(.layer(2), at: 1_050)
            XCTAssertEqual(pad.board.commands, [.status])
            XCTAssertNil(monitor.session.active)
            pad.simulatePresetDuration(.milliseconds(240))
            await pad.send(.attach, at: 1_100)
            try await bench.wait("Fresh connection, active layer and both agent receipts") {
                monitor.bindings.enabled && monitor.session.active == Fixture.second &&
                    monitor.outcomes.agentLights?.statuses == [1: .accepted, 2: .accepted]
            }
            XCTAssertEqual(pad.board.keyLights, [1: self.focused, 2: self.done])
            XCTAssertEqual(pad.board.commands, [.status, .status, .keys([17], self.focused), .keys([18], self.done)])
            self.assertNoActions(bench)
        }
    }

    func testEntryReceiptsSurviveContactAndResetButNotClearingActivity() async throws {
        try await PadBench.run(.bluetooth, layer: 4, options: .init(lighting: .agents)) { bench in
            let monitor = bench.monitor, pad = bench.device
            await pad.send(.layer(2), at: 1)
            try await bench.wait("Each entry light has its own reply") {
                monitor.outcomes.agentLights?.statuses == [1: .accepted, 2: .accepted]
            }
            let entry = try XCTUnwrap(monitor.outcomes.agentLights)
            XCTAssertEqual(entry.layer, 2)
            await pad.contact(1, down: true, at: 900)
            try await bench.wait("Press replaces the latest update") { pad.board.keyLights[1]?.color == 0x19cbac }
            await pad.contact(1, down: false, at: 1_900)
            await pad.send(.layer(4), at: 2_000)
            try await bench.wait("Leaving resets the lights") { pad.board.lights.isEmpty }
            XCTAssertEqual(monitor.outcomes.agentLights, entry)
            monitor.resetCounts()
            XCTAssertNil(monitor.outcomes.agentLights)
            await pad.send(.layer(2), at: 3_000)
            try await bench.wait("A new visit has fresh receipts") {
                monitor.outcomes.agentLights?.statuses.count == 2
            }
            XCTAssertNotEqual(monitor.outcomes.agentLights, entry)
            await pad.send(.detach, at: 4_000)
            await pad.send(.attach, at: 4_500)
            try await bench.wait("A new connection drops the old evidence") { monitor.outcomes.agentLights == nil }
            XCTAssertTrue(bench.mac.events.isEmpty)
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
        }
    }

    func testPassingThroughAnAgentLayerDoesNotLeaveLightsOrPollTheProvider() async throws {
        try await PadBench.run(.bluetooth, layer: 4, options: .init(lighting: .agents)) { bench in
            let pad = bench.device
            await pad.send(.layer(2), at: 10)
            await pad.send(.layer(3), at: 60)
            await pad.send(.layer(2), at: 100)
            try await bench.wait("Only the last layer should light") { pad.board.keyLights.count == 2 }
            XCTAssertEqual(bench.mac.virtualRex.samples, 1)
            XCTAssertEqual(pad.board.commands.count, 3)
            self.assertNoActions(bench)
        }
    }

    // Enter by focusing the linked app, with the real selection, notification,
    // status reader and light queues running. No key or simulated tap triggers it.
    private func dockEntry(lostPaints: Int = 0, emptySamples: Int = 0, preset: Duration = .zero,
                           checkReentry: Bool = false) async throws {
        let mac = SimulatedMac()
        mac.virtualRex.secondPhase = .done
        mac.virtualRex.emptySamples = emptySamples
        try await PadBench.run(.bluetooth, layer: 4, approval: .remember,
                               options: .init(lighting: .agents, linking: true), mac: mac) { bench in
            let pad = bench.device
            pad.loseNextPaints(lostPaints)
            pad.simulatePresetDuration(preset)
            let app = SimulatedMac.app(2)
            mac.foreground.withLock { $0 = app }
            await bench.monitor.focused(app)?.value
            let expected = [1: self.focused, 2: self.done]
            try await bench.wait("App focus lights both keys before a press", timeout: .seconds(2)) {
                pad.board.layer == 2 && pad.board.keyLights == expected
            }
            XCTAssertEqual(mac.virtualRex.samples, 1 + emptySamples)
            XCTAssertEqual(pad.board.commands.count, 4 + lostPaints)
            if checkReentry {
                await pad.send(.layer(4), at: 900)
                try await bench.wait("Leaving releases both lights") { pad.board.lights.isEmpty }
                await pad.send(.layer(2), at: 1_500)
                try await bench.wait("Sensor entry also lights both keys", timeout: .seconds(2)) {
                    pad.board.keyLights == expected
                }
            }
            self.assertNoActions(bench)
        }
    }

    private func assertNoActions(_ bench: PadBench) {
        XCTAssertTrue(bench.mac.rex.requests.isEmpty)
        XCTAssertTrue(bench.mac.events.isEmpty)
        XCTAssertEqual(bench.monitor.session.completed, 0)
    }
}
