import Foundation
import os
import XCTest
@testable import CreatorMicroMonitor

/// Only the native transport is scripted. PadSource owns the queues, cache
/// validation, request correlation, readback deadline and controller lease.
private final class PadScript: Sendable {
    enum Step: Equatable {
        case open, connected, read(Int), ready(Int), set(Int), refused, close, drained, stopped
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var lease: URL { root.appendingPathComponent("lease") }
    private let log = OSAllocatedUnfairLock(initialState: [Step]())
    var steps: [Step] { log.withLock { $0 } }
    let ready = XCTestExpectation(description: "Initial status or refusal")
    let changed = XCTestExpectation(description: "Confirmed layer from readback")
    let stopped = XCTestExpectation(description: "Stop completion on main")

    init() throws {
        let cache = root.appendingPathComponent("serial-creator_micro_v2-test")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Fixture.keymap().write(to: cache.appendingPathComponent("keymap.json"))
        try Fixture.actions.write(to: cache.appendingPathComponent("smart_actions.json"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func record(_ step: Step) { log.withLock { $0.append(step) } }

    func start(ownerPresent: Bool = false,
               intentCurrent: @escaping @Sendable (LayerIntent) -> Bool = {
                   $0.valid(foreground: nil)
               }) -> PadSource {
        let configuration = PadSource.Configuration(
            driver: { [self] queue in
                dispatchPrecondition(condition: .onQueue(queue))
                XCTAssertFalse(Thread.isMainThread)
                return ScriptedPad(queue: queue, script: self)
            },
            cacheRoot: root, leaseURL: lease,
            ownerPresent: { ownerPresent }, intentCurrent: intentCurrent)
        return PadSource(configuration: configuration) { [self] message in
            XCTAssertFalse(Thread.isMainThread)
            switch message {
            case .link(.otherController):
                record(.refused)
                ready.fulfill()
            case .connected(1, .usb, .success):
                record(.connected)
            case .activity(1, .layer(let position)?, let time, .ready, false, let source):
                XCTAssertEqual(source, position == Fixture.first ? nil : .picker)
                XCTAssertEqual(time, 123)
                record(.ready(position.layer))
                if position == Fixture.first { ready.fulfill() }
                if position == Fixture.second { changed.fulfill() }
            case .power(1, nil), .activity(1, nil, _, .reading, false, _), .activity(1, nil, _, .changing, false, _):
                break
            default:
                XCTFail("Unexpected message from synthetic pad: \(message)")
            }
        }
    }

    @MainActor
    func stop(_ source: PadSource) {
        source.stop { [self] in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNotNil(ControllerLease(url: lease))
            record(.stopped)
            stopped.fulfill()
        }
    }
}

private final class ScriptedPad: DeviceTransport {
    let queue: DispatchQueue
    let script: PadScript
    private var receive: ((DeviceInput) -> Void)?
    private var layer = 1

    init(queue: DispatchQueue, script: PadScript) {
        self.queue = queue
        self.script = script
    }

    func open(receive: @escaping (DeviceInput) -> Void) -> PadLink? {
        dispatchPrecondition(condition: .onQueue(queue))
        XCTAssertFalse(Thread.isMainThread)
        XCTAssertNil(ControllerLease(url: script.lease))
        script.record(.open)
        self.receive = receive
        queue.async(execute: DispatchWorkItem {
            receive(.attached(.init(id: 8, transport: .usb, serial: "test", product: 0x8297)))
        })
        return nil
    }

    func write(_ report: [UInt8], to device: UInt) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        XCTAssertFalse(Thread.isMainThread)
        XCTAssertEqual(device, 8)
        XCTAssertEqual(report.count, Report.size)
        guard let frame = Report.Frame(report: report), frame.channel == .rpc,
              let body = try? JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any],
              let id = body["id"] as? Int else {
            XCTFail("Invalid report")
            return false
        }
        let result: String
        switch body["method"] as? String {
        case "device.status":
            script.record(.read(layer))
            result = #"{"profile_index":0,"layer_index":\#(layer)}"#
        case "kb.pl.set":
            let params = body["params"] as? [String: Int]
            XCTAssertEqual(params, ["l": 2])
            layer = 2
            script.record(.set(layer))
            // Acknowledge only. The real deadline must request readback.
            result = #"{"ok":1}"#
        default:
            XCTFail("Unexpected output method")
            return false
        }
        let response = Array(#"{"id":\#(id),"result":\#(result)}"#.utf8)
        queue.async(execute: DispatchWorkItem { [self] in
            for offset in stride(from: 0, to: response.count, by: Report.maxPayload) {
                let chunk = response.dropFirst(offset).prefix(Report.maxPayload)
                receive?(.report(8, 6, [6, 2, UInt8(chunk.count)] + chunk, 123))
            }
        })
        return true
    }

    func close(_ done: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        XCTAssertFalse(Thread.isMainThread)
        script.record(.close)
        queue.async(execute: DispatchWorkItem { [self] in
            // The manager is still draining after close has returned.
            XCTAssertNil(ControllerLease(url: script.lease))
            receive?(.removed(8))
            receive = nil
            script.record(.drained)
            done()
        })
    }
}

final class PadSourceTests: XCTestCase {
    @MainActor
    private func waitFor(_ event: XCTestExpectation) async {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 5)
        XCTAssertEqual(result, .completed, event.description)
    }

    @MainActor
    func testSelectionRequiresStatusReadbackAndStopReleasesLeaseAfterDrain() async throws {
        let script = try PadScript()
        let source = script.start()
        await waitFor(script.ready)
        source.select(.init(position: Fixture.second, from: Fixture.first, connection: 1, intent: LayerIntent()))
        await waitFor(script.changed)
        script.stop(source)
        await waitFor(script.stopped)
        XCTAssertEqual(script.steps, [.open, .connected, .read(1), .ready(1),
                                      .set(2), .read(2), .ready(2), .close, .drained, .stopped])
    }

    @MainActor
    func testFocusValidationOnRealDeviceQueueBeforeAndAfterStop() async throws {
        let script = try PadScript()
        let source = script.start()
        await waitFor(script.ready)
        let request = LiveActionCheck(connection: 1, position: Fixture.first, revision: try Fixture.layout().revision)
        let ready = await source.permitsAction(request) { true }
        XCTAssertTrue(ready)
        let declined = await source.permitsAction(request) { false }
        XCTAssertFalse(declined)
        let stoppedDuringRead = await source.permitsAction(request) {
            script.stop(source)
            return true
        }
        XCTAssertFalse(stoppedDuringRead)
        let retired = await source.permitsAction(request) { true }
        XCTAssertFalse(retired)
        await waitFor(script.stopped)
        XCTAssertEqual(script.steps, [.open, .connected, .read(1), .ready(1), .close, .drained, .stopped])
    }

    @MainActor
    func testOwnerRefusesBeforeOpening() async throws {
        let script = try PadScript()
        let source = script.start(ownerPresent: true)
        await waitFor(script.ready)
        script.stop(source)
        await waitFor(script.stopped)
        XCTAssertEqual(script.steps, [.refused, .stopped])
    }

    @MainActor
    func testStopRetiresAnInFlightSelectionBeforeTheQueueDrains() async throws {
        let script = try PadScript()
        let entered = XCTestExpectation(description: "Queue checking intent")
        let resume = DispatchSemaphore(value: 0)
        let source = script.start { _ in
            entered.fulfill()
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            return true
        }
        await waitFor(script.ready)
        source.select(.init(position: Fixture.second, from: Fixture.first, connection: 1, intent: LayerIntent()))
        await waitFor(entered)
        script.stop(source)
        resume.signal()
        await waitFor(script.stopped)
        XCTAssertEqual(script.steps, [.open, .connected, .read(1), .ready(1), .close, .drained, .stopped])
    }
}
