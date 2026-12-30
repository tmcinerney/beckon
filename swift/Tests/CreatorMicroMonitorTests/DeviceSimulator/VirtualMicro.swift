import Foundation
import os
@testable import CreatorMicroMonitor

/// The only swap below PadSource. Deliver packets on its actual callback
/// queue and re-enter it asynchronously for replies, just as IOKit would.
final class VirtualMicro: Sendable {
    enum Stimulus: Sendable {
        case attach, detach, layer(Int), down(Int), up(Int)
        case fragment([UInt8]), deliverLate
    }

    struct State: Sendable {
        var firmware: PadFirmware
        var handle: UInt = 0
        var attached = false
        var refusedWrites = 0
        var faults: [String] = []
        var failAfter: Int?
    }

    private struct Port {
        let queue: DispatchQueue
        let receive: (DeviceInput) -> Void
    }

    let transport: Transport
    private let serial: String
    private let data: OSAllocatedUnfairLock<State>
    // DeviceTransport callbacks are not Sendable. They are installed, invoked
    // and released on the exact queue supplied by PadSource.
    private let port = OSAllocatedUnfairLock<Port?>(uncheckedState: nil)
    var state: State { data.withLock { $0 } }
    var board: PadFirmware { state.firmware }

    init(transport: Transport, layer: Int, serial: String) {
        self.transport = transport
        self.serial = serial
        data = OSAllocatedUnfairLock(initialState: State(firmware: PadFirmware(layer: layer)))
    }

    func makeDriver(_ queue: DispatchQueue) -> DeviceTransport {
        Driver(queue: queue, device: self)
    }

    func fault(_ fault: PadFirmware.Fault) {
        data.withLock { $0.firmware.nextFault = fault }
    }

    func loseNextPaints(_ count: Int) {
        data.withLock { $0.firmware.lostPaints = count }
    }

    func simulatePresetDuration(_ duration: Duration) {
        data.withLock { $0.firmware.presetDuration = duration }
    }

    func simulateIdleLights() {
        data.withLock { $0.firmware.lightsIdle = true }
    }

    func failWrite(after reports: Int) {
        data.withLock { $0.failAfter = $0.firmware.writes + reports }
    }

    /// A contact is a physical position on the reference pad. For recorded
    /// wire events, use send directly with the observed Smart Action number.
    @MainActor
    func contact(_ position: Int, down: Bool, at ms: Int) async {
        guard let route = board.route(for: position) else {
            data.withLock { $0.faults.append("No recorded route for contact") }
            return
        }
        await send(down ? .down(route) : .up(route), at: ms)
    }

    /// Barrier on the input queue and then the display queue. The timestamp is
    /// the original event time, so a long trace need not run in real time.
    @MainActor
    func send(_ event: Stimulus, at ms: Int) async {
        guard let queue = port.withLockUnchecked({ $0?.queue }) else {
            data.withLock { $0.faults.append("Stimulus sent after the transport closed") }
            return
        }
        await withCheckedContinuation { done in
            queue.async { [self] in
                input(event, at: ms)
                DispatchQueue.main.async { done.resume() }
            }
        }
    }

    private func input(_ event: Stimulus, at time: Int) {
        let handle = state.handle
        switch event {
        case .attach:
            let next = data.withLock {
                $0.handle += 1
                $0.attached = true
                $0.firmware.loadPreset()
                return $0.handle
            }
            deliver(.attached(PadDevice(id: next, transport: transport, serial: serial, product: 0x8298)))
        case .detach:
            data.withLock {
                $0.attached = false
                $0.firmware.disconnect()
            }
            deliver(.removed(handle))
        case .layer(let index):
            let text = data.withLock { $0.firmware.sensor(index) }
            deliver(text, from: handle, at: time)
        case .down(let route), .up(let route):
            let level: Int
            if case .down = event {
                data.withLock { $0.firmware.lightsIdle = false }
                level = 1
            } else {
                level = 0
            }
            deliver(#"{"m":"kb.sa","p":{"sa":\#(route),"act":\#(level)}}"#, from: handle, at: time)
        case .deliverLate:
            let messages = data.withLock { $0.firmware.deliverLate() }
            if messages.isEmpty { data.withLock { $0.faults.append("No delayed reply to deliver") } }
            for message in messages { deliver(message, from: handle, at: time) }
        case .fragment(let payload):
            deliver(.report(handle, 6, [6, 2, UInt8(payload.count)] + payload, time))
        }
    }

    private func deliver(_ input: DeviceInput) {
        guard let current = port.withLockUnchecked({ $0 }) else { return }
        dispatchPrecondition(condition: .onQueue(current.queue))
        current.receive(input)
    }

    private func deliver(_ text: String, from handle: UInt, at time: Int) {
        let message = Array(("\r\n" + text + "\r\n").utf8)
        // Cover two callback shapes independently of the app's encoder.
        // Small BLE chunks are a stress case, not a measured MTU.
        let size = transport == .bluetooth ? 19 : 61
        for offset in stride(from: 0, to: message.count, by: size) {
            let part = message.dropFirst(offset).prefix(size)
            var packet = [UInt8(2), UInt8(part.count)] + part
            if transport == .usb {
                packet.insert(6, at: 0)
                packet += Array(repeating: 0, count: 64 - packet.count)
            }
            deliver(.report(handle, 6, Array(packet), time))
        }
    }

    private func output(_ packet: [UInt8], to handle: UInt, on queue: DispatchQueue) -> Bool {
        let responses: [String]? = data.withLock { state in
            guard state.attached, handle == state.handle else {
                state.faults.append("Write to old or missing device")
                return nil
            }
            if state.failAfter == state.firmware.writes {
                state.failAfter = nil
                state.refusedWrites += 1
                return nil
            }
            do {
                return try state.firmware.write(packet)
            } catch {
                state.faults.append("Invalid output \(error)")
                return nil
            }
        }
        guard let responses else { return false }
        if !responses.isEmpty {
            queue.async { [self] in
                for reply in responses { deliver(reply, from: handle, at: 0) }
            }
        }
        return true
    }

    private final class Driver: DeviceTransport {
        let queue: DispatchQueue
        let device: VirtualMicro

        init(queue: DispatchQueue, device: VirtualMicro) {
            self.queue = queue
            self.device = device
        }

        func open(receive: @escaping (DeviceInput) -> Void) -> PadLink? {
            dispatchPrecondition(condition: .onQueue(queue))
            device.port.withLockUnchecked { $0 = Port(queue: queue, receive: receive) }
            queue.async { [device] in device.input(.attach, at: 0) }
            return nil
        }

        func write(_ report: [UInt8], to id: UInt) -> Bool {
            dispatchPrecondition(condition: .onQueue(queue))
            return device.output(report, to: id, on: queue)
        }

        func close(_ done: @escaping () -> Void) {
            dispatchPrecondition(condition: .onQueue(queue))
            device.port.withLockUnchecked { $0 = nil }
            done()
        }
    }
}
