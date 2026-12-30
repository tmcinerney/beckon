import CoreGraphics
import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class PadFaultTests: XCTestCase {
    func testMissingRestoreReplyStaysWithItsLayerAndDoesNotRepeatOnEverySwitch() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let pad = bench.device, monitor = bench.monitor
            pad.fault(.loseReply)
            await pad.contact(12, down: true, at: 0)
            try await bench.wait("both red mic lights") { pad.board.keyLights.count == 2 }
            pad.fault(.loseReply)
            await pad.contact(12, down: false, at: 1_730)
            try await bench.wait("release sent before changing layer") {
                monitor.outcomes.lastRestore?.report.status == .sent && pad.board.lights.isEmpty
            }
            await pad.send(.layer(4), at: 1_850)
            try await bench.wait("the release times out while viewing another layer") {
                monitor.outcomes.lastRestore?.report.status == .unconfirmed
            }
            XCTAssertEqual(monitor.outcomes.lastRestore?.layer, 2)
            XCTAssertEqual(monitor.outcomes.lastUpdate?.report.status, .unconfirmed,
                           "The earlier paint also timed out, even though a reset followed")
            XCTAssertNil(monitor.keyLightReport, "An unrelated layer should not show the old warning")
            for (i, layer) in [5, 1, 2].enumerated() {
                await pad.send(.layer(layer), at: 4_000 + i * 200)
            }
            XCTAssertEqual(pad.board.commands.count, 3, "Only the initial status, press and release")
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])

            // Until a restore is acknowledged, retain one final cleanup on shutdown.
            await monitor.shutdown()
            XCTAssertEqual(pad.board.commands.count, 4)
            XCTAssertEqual(pad.board.commands.last, .keys([23, 24], nil))
        }
    }

    func testLostLightRepliesNeverImplyAcceptanceOrSuppressRelease() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let m = bench.monitor, pad = bench.device
            pad.fault(.loseReply)
            await pad.send(.down(24), at: 100)
            try await bench.wait("paint timeout") { m.outcomes.lastUpdate?.report.status == .unconfirmed }
            XCTAssertEqual(pad.board.lights.count, 2)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
            pad.fault(.loseReply)
            await pad.send(.up(24), at: 1_200)
            try await bench.wait("restore timeout") { m.outcomes.lastRestore?.report.status == .unconfirmed }
            XCTAssertTrue(pad.board.lights.isEmpty)
            XCTAssertEqual(pad.board.commands.count, 3, "No paint retry after losing the acknowledgement")
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
        }
    }

    func testRefusedPaintStillEndsDictationAndDoesNotClaimRed() async throws {
        try await PadBench.run(.usb) { bench in
            let m = bench.monitor, pad = bench.device
            pad.fault(.refuse)
            await pad.send(.down(23), at: 1)
            try await bench.wait("paint refusal") { m.outcomes.lastUpdate?.report.status == .rejected }
            XCTAssertTrue(pad.board.lights.isEmpty)
            await pad.send(.up(23), at: 830)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(m.outcomes.counts.releases, 1)
            XCTAssertEqual(m.outcomes.lastUpdate?.report.status, .rejected)
        }
    }

    func testTransportFailureHalfwayThroughPaintEndsTheShortcutAndStopsWriting() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let pad = bench.device, m = bench.monitor
            pad.failWrite(after: 1)
            await pad.send(.down(23), at: 1)
            try await bench.wait("partial command retired the stream") { m.session.link == .unavailable }
            await m.shutdown()
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(m.outcomes.counts.interrupted, 1)
            XCTAssertFalse(m.bindings.enabled)
            XCTAssertEqual(pad.state.refusedWrites, 1)
            XCTAssertTrue(pad.board.incomplete, "Do not append a retry or a clear to a truncated command")
            XCTAssertEqual(pad.board.commands, [.status])
            XCTAssertTrue(pad.board.lights.isEmpty)
        }
    }

    func testUnplugDuringDictationThenResumeDoesNotReplayTheOldContact() async throws {
        try await PadBench.run(.bluetooth, approval: .remember) { bench in
            let pad = bench.device, m = bench.monitor
            await pad.send(.down(24), at: 100)
            try await bench.wait("paint reply") { m.outcomes.lastUpdate?.report.status == .accepted }
            await pad.send(.down(23), at: 146)
            await pad.send(.detach, at: 650)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(m.outcomes.counts.interrupted, 1)
            XCTAssertFalse(m.bindings.enabled)
            let writes = pad.board.commands.count
            await pad.send(.attach, at: 10_000)
            try await bench.wait("matching device and saved approval rechecked") { m.bindings.enabled }
            XCTAssertEqual(Array(pad.board.commands.dropFirst(writes)), [.status])
            XCTAssertNil(m.outcomes.lastUpdate)
            XCTAssertNil(m.outcomes.lastRestore, "No restoration receipt exists for a disconnected pad")
            await pad.send(.up(23), at: 10_100)
            await pad.send(.up(24), at: 10_110)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            await pad.send(.down(23), at: 11_000)
            try await bench.wait("fresh paint") { m.outcomes.lastUpdate?.report.status == .accepted }
            await pad.send(.up(23), at: 12_000)
            try await bench.wait("fresh release") { m.outcomes.lastRestore?.report.status == .accepted }
            XCTAssertTrue(pad.board.lights.isEmpty)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp, .keyDown, .keyUp])
        }
    }

    func testUSBLightingOffKeepsHoldAndDisconnectReleaseIndependentOfBluetoothAgents() async throws {
        let options = PadBench.Options(lighting: .off, bluetoothLighting: .agents)
        try await PadBench.run(.usb, approval: .remember, options: options) { bench in
            let pad = bench.device, monitor = bench.monitor, mac = bench.mac
            XCTAssertEqual(monitor.preferences.keyLighting(for: .bluetooth), .agents)
            XCTAssertEqual(monitor.preferences.glow(for: .usb), .device)
            await pad.contact(12, down: true, at: 100)
            try await bench.wait("USB wide mic starts one held shortcut") { mac.events.map(\.type) == [.keyDown] }
            await pad.contact(11, down: true, at: 146)
            await pad.contact(12, down: false, at: 650)
            XCTAssertEqual(mac.events.map(\.type), [.keyDown])
            await pad.send(.detach, at: 700)
            XCTAssertEqual(mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(monitor.outcomes.counts.interrupted, 1)

            await pad.send(.attach, at: 1_000)
            try await bench.wait("USB device and reviewed bindings revalidated") { monitor.bindings.enabled }
            await pad.contact(11, down: false, at: 1_100)
            XCTAssertEqual(mac.events.map(\.type), [.keyDown, .keyUp])
            await pad.contact(11, down: true, at: 1_300)
            try await bench.wait("New physical contact sends down") { mac.events.count == 3 }
            await pad.contact(11, down: false, at: 2_100)
            XCTAssertEqual(mac.events.map(\.type), [.keyDown, .keyUp, .keyDown, .keyUp])
            XCTAssertEqual(monitor.outcomes.counts.holds, 2)
            XCTAssertEqual(monitor.outcomes.counts.releases, 2)
            XCTAssertEqual(monitor.outcomes.counts.interrupted, 1)
            XCTAssertNil(monitor.outcomes.lastUpdate)
            XCTAssertNil(monitor.outcomes.lastRestore)
            XCTAssertEqual(pad.board.commands, [.status, .status])
            XCTAssertTrue(mac.rex.requests.isEmpty)
        }
    }

    func testLatePaintReplyCannotUndoOrMisreportAnAcceptedClear() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let pad = bench.device, m = bench.monitor
            pad.fault(.delayReply)
            await pad.contact(11, down: true, at: 100)
            try await bench.wait("paint applied without a reply") {
                pad.board.keyLights.count == 2 && m.outcomes.lastUpdate?.report.status == .sent
            }
            await pad.contact(11, down: false, at: 900)
            try await bench.wait("clear answered first") { m.outcomes.lastRestore?.report.status == .accepted }
            await pad.send(.deliverLate, at: 980)
            try await bench.wait("the late reply completes only the earlier update") {
                m.outcomes.lastUpdate?.report.status == .accepted
            }
            XCTAssertEqual(m.keyLightReport?.restoring, true)
            XCTAssertEqual(m.keyLightReport?.status, .accepted)
            XCTAssertEqual(pad.board.commands.count, 3)
            XCTAssertTrue(pad.board.lights.isEmpty)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
        }
    }

    func testInterruptedReleasePacketIsCleanedUpByTheRealWatchdog() async throws {
        try await PadBench.run(.bluetooth) { bench in
            let pad = bench.device, m = bench.monitor
            await pad.contact(12, down: true, at: 100)
            try await bench.wait("paint") { m.outcomes.lastUpdate?.report.status == .accepted }
            await pad.send(.fragment(Array(#"{"m":"kb.sa","p":{"sa":24,"act":"#.utf8)), at: 800)
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown])
            // The real watch runs every two seconds and accepts partial data
            // for at most one interval. Allow two ticks plus a scheduling margin.
            try await bench.wait("damaged stream retired", timeout: .seconds(7)) {
                m.session.link == .unavailable && !m.bindings.enabled
            }
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(m.outcomes.counts.interrupted, 1)
            XCTAssertEqual(pad.board.commands.last, .keys([23, 24], nil))
            XCTAssertTrue(pad.board.lights.isEmpty)
        }
    }

    func testChangedSyntheticCacheWithdrawsAuthorityBeforeTheNextContact() async throws {
        try await PadBench.run(.usb) { bench in
            let map = bench.root.appending(path: "serial-creator_micro_v2_pro-fixture/keymap.json")
            // This is always our disposable fixture. Never edit an input cache.
            try Data("{}".utf8).write(to: map, options: .atomic)
            await bench.device.contact(11, down: true, at: 150)
            try await bench.wait("cache invalidation") { bench.monitor.session.control == .layoutChanged }
            await bench.device.contact(11, down: false, at: 1_500)
            XCTAssertFalse(bench.monitor.bindings.enabled)
            XCTAssertTrue(bench.mac.events.isEmpty)
            XCTAssertEqual(bench.device.board.commands, [.status])
        }
    }

    func testClosingServiceWithMicHeldDrainsBothOutputsOnTheOriginalConnection() async throws {
        try await PadBench.run(.usb) { bench in
            await bench.device.send(.down(24), at: 1_000)
            try await bench.wait("paint") { bench.device.board.lights.count == 2 }
            await bench.monitor.shutdown()
            XCTAssertEqual(bench.mac.events.map(\.type), [.keyDown, .keyUp])
            XCTAssertEqual(bench.device.board.commands.last, .keys([23, 24], nil))
            XCTAssertTrue(bench.device.board.lights.isEmpty)
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
        }
    }
}
