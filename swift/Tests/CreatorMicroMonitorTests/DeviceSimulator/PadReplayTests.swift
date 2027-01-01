import XCTest
@testable import CreatorMicroMonitor

/// Elapsed milliseconds and projected notifications from two attended USB
/// sessions on 0.7.0. Only event fields survived. The virtual transport adds
/// framing and responds to the preview's own startup status requests.
@MainActor
final class PadReplayTests: XCTestCase {
    typealias Step = (ms: Int, input: VirtualMicro.Stimulus)

    private let first: [Step] = [
        (0, .layer(5)),
        (21_441, .layer(1)),
        (23_402, .layer(2)),
        (120_044, .down(17)),
        (120_321, .up(17)),
        (122_235, .down(18)),
        (122_383, .up(18)),
        (126_330, .down(17)),
        (127_526, .up(17)),
        (157_083, .layer(3)),
        (161_333, .down(25)),
        (161_697, .up(25)),
        (165_379, .layer(4)),
    ]

    private let reconnect: [Step] = [
        (0, .detach),
        (16_050, .attach),
        (51_960, .layer(5)),
        (69_257, .layer(1)),
        (71_421, .layer(2)),
        (86_837, .down(17)),
        (87_097, .up(17)),
        (90_790, .down(18)),
        (90_820, .up(18)),
        (90_980, .down(18)),
        (91_013, .up(18)),
        (93_580, .down(17)),
        (95_243, .up(17)),
        (204_454, .down(17)),
        (205_349, .up(17)),
        (206_208, .down(18)),
        (206_262, .up(18)),
        (206_290, .down(18)),
        (207_317, .up(18)),
        (208_202, .down(17)),
        (209_221, .up(17)),
        (249_527, .layer(3)),
        (278_725, .down(25)),
        (279_340, .up(25)),
        (310_568, .down(26)),
        (311_947, .up(26)),
        (314_370, .down(26)),
        (315_529, .up(26)),
        (318_121, .down(26)),
        (319_138, .up(26)),
        (360_331, .down(25)),
        (360_942, .detach),
        (370_278, .attach),
        (395_107, .layer(4)),
    ]

    private func replay(_ trace: [Step], on bench: PadBench) async throws -> [Int] {
        var releases = [Int]()
        for (ms, input) in trace {
            let before = bench.monitor.session.completed
            await bench.device.send(input, at: ms)
            let session = bench.monitor.session
            switch input {
            case .attach:
                try await bench.wait("new connection has its own status") { bench.monitor.session.control == .ready }
            case .detach:
                XCTAssertFalse(session.keyHeld)
                XCTAssertNil(session.active)
            case .layer(let number):
                XCTAssertEqual(session.active, .init(profile: 0, layer: number))
            case .down:
                XCTAssertTrue(session.keyHeld)
            case .up:
                XCTAssertFalse(session.keyHeld)
                XCTAssertEqual(session.completed, before + 1)
                releases.append(try XCTUnwrap(session.history.first?.duration))
            case .fragment, .deliverLate: XCTFail("Unexpected synthetic fault in a recorded trace")
            }
        }
        return releases
    }

    func testThirteenRecordedNotificationsKeepTwoLayersAndExactDurations() async throws {
        try await PadBench.run(.usb, layer: 4, approval: .disabled, layoutRoot: PadBench.reference) { bench in
            let times = try await replay(first, on: bench)
            XCTAssertEqual(times, [277, 148, 1_196, 364])
            let s = bench.monitor.session
            XCTAssertEqual(s.rawEdges, 8)
            XCTAssertEqual(s.completed, 4)
            XCTAssertEqual(s.cancelled, 0)
            XCTAssertEqual(s.counts[.init(position: Fixture.second, number: 1)], 2)
            XCTAssertEqual(s.counts[.init(position: .init(profile: 0, layer: 3), number: 1)], 1)
            XCTAssertEqual(bench.device.board.commands, [.status])
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
            XCTAssertTrue(bench.mac.events.isEmpty)
        }
    }

    func testThirtyRecordedNotificationsKeepSplitPulseAndCancelUnpluggedHold() async throws {
        try await PadBench.run(.usb, layer: 4, approval: .disabled, layoutRoot: PadBench.reference) { bench in
            let times = try await replay(reconnect, on: bench)
            // Two complete signals separated by 28 ms were seen during a
            // single physical hold. Preserve the evidence, including its gap.
            XCTAssertEqual(times, [260, 30, 33, 1_663, 895, 54, 1_027, 1_019, 615, 1_379, 1_159, 1_017])
            let s = bench.monitor.session
            XCTAssertEqual(s.rawEdges, 25)
            XCTAssertEqual(s.completed, 12)
            XCTAssertEqual(s.cancelled, 1)
            XCTAssertEqual(s.active?.layer, 4)
            XCTAssertTrue(s.counts.isEmpty, "Per-key counts must restart on a new connection")
            XCTAssertEqual(bench.device.board.commands, [.status, .status, .status])
            XCTAssertTrue(bench.mac.rex.requests.isEmpty)
            XCTAssertTrue(bench.mac.events.isEmpty)
        }
    }

    func testBluetoothDurationsDispatchOnlyTwoShortTapsOnTheAssignedLayer() async throws {
        // Measured durations. Intervals and HID framing are synthetic.
        try await PadBench.run(.bluetooth, options: .init(lighting: .off), layoutRoot: PadBench.reference) { bench in
            let pad = bench.device
            for (route, start, length) in [(18, 200, 134), (17, 5_000, 133), (17, 7_000, 1_785)] {
                await pad.send(.down(route), at: start)
                await pad.send(.up(route), at: start + length)
                await bench.monitor.bindings.job?.value
            }
            await pad.send(.layer(3), at: 10_000)
            await pad.send(.down(25), at: 12_000)
            await pad.send(.up(25), at: 13_110)
            await bench.monitor.bindings.job?.value
            XCTAssertEqual(bench.monitor.session.completed, 4)
            XCTAssertEqual(bench.mac.rex.requests, [PinnedFixture.two, PinnedFixture.one])
            XCTAssertEqual(pad.board.commands, [.status])
            XCTAssertTrue(bench.mac.events.isEmpty)
        }
    }
}
