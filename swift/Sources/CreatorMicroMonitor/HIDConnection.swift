import Foundation
import IOKit.hid
import IOKit.hidsystem

enum PadOpen {
    static func failure(_ result: IOReturn, keyboard: Bool, granted: Bool) -> PadLink {
        if result == kIOReturnNotPermitted || result == kIOReturnNotPrivileged ||
            (keyboard && !granted) { return .needsAccess }
        return .unavailable
    }
}

/// Only this type knows about IOKit handles. Its manager, callbacks and
/// device dictionary all belong to the same dispatch queue.
final class HIDConnection: DeviceTransport {
    private let queue: DispatchQueue
    private var manager: IOHIDManager?
    private var devices: [UInt: (device: IOHIDDevice, timestamp: HIDTimestamp)] = [:]
    private var input: ((DeviceInput) -> Void)?
    private var onClose: (() -> Void)?

    init(queue: DispatchQueue) { self.queue = queue }

    func open(receive: @escaping (DeviceInput) -> Void) -> PadLink? {
        dispatchPrecondition(condition: .onQueue(queue))
        precondition(manager == nil)
        input = receive
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        self.manager = manager
        let context = Unmanaged.passUnretained(self).toOpaque()
        let criteria: [[String: Any]] = [0x8297, 0x8298].map { product in
            [kIOHIDVendorIDKey: 0x303a, kIOHIDProductIDKey: product,
             kIOHIDDeviceUsagePageKey: 0xff00, kIOHIDDeviceUsageKey: 1]
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, criteria as CFArray)
        let matches = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        let keyboard = matches.contains(where: Self.isKeyboard)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context else { return }
            Unmanaged<HIDConnection>.fromOpaque(context).takeUnretainedValue().attach(device, result: result)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<HIDConnection>.fromOpaque(context).takeUnretainedValue().remove(device)
        }, context)
        IOHIDManagerRegisterInputReportWithTimeStampCallback(manager, {
            context, result, sender, type, id, bytes, count, ticks in
            guard let context, type == kIOHIDReportTypeInput, id == Report.id, let sender else { return }
            let connection = Unmanaged<HIDConnection>.fromOpaque(context).takeUnretainedValue()
            let device = UInt(bitPattern: sender)
            let now = Int(ProcessInfo.processInfo.systemUptime * 1_000)
            guard result == kIOReturnSuccess, count > 0, count <= Report.size else {
                // Never read an invalid buffer. An empty vendor report signals
                // loss of framing on this device, just like a truncated header.
                connection.input?(.report(device, id, [], now))
                return
            }
            let time = connection.devices[device]?.timestamp.milliseconds(ticks, receivedAt: now) ?? now
            let copy = Array(UnsafeBufferPointer(start: bytes, count: count))
            connection.input?(.report(device, id, copy, time))
        }, context)
        IOHIDManagerSetDispatchQueue(manager, queue)
        // The handler retains the callback context through the final queued
        // event, including a failed open. Break ownership only after Cancel.
        IOHIDManagerSetCancelHandler(manager) { [self] in finishClose() }
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerActivate(manager)
        return result == kIOReturnSuccess ? nil
            : PadOpen.failure(result, keyboard: keyboard, granted: Self.accessGranted)
    }

    private func attach(_ device: IOHIDDevice, result: IOReturn) {
        dispatchPrecondition(condition: .onQueue(queue))
        let keyboard = Self.isKeyboard(device)
        guard result == kIOReturnSuccess, !keyboard || Self.accessGranted else {
            input?(.failed(PadOpen.failure(result, keyboard: keyboard, granted: Self.accessGranted)))
            return
        }
        let id = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        guard devices[id] == nil else { return }
        guard let name = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String,
              let transport = Transport(hidName: name) else {
            input?(.failed(.unavailable))
            return
        }
        devices[id] = (device, HIDTimestamp())
        let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String
        let product = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
        input?(.attached(PadDevice(id: id, transport: transport, serial: serial, product: product)))
    }

    private func remove(_ device: IOHIDDevice) {
        dispatchPrecondition(condition: .onQueue(queue))
        let id = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        if devices.removeValue(forKey: id) != nil { input?(.removed(id)) }
    }

    func write(_ report: [UInt8], to id: UInt) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let device = devices[id]?.device, report.count == Report.size,
              report.first == Report.id else { return false }
        return report.withUnsafeBufferPointer { bytes in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(Report.id),
                                 bytes.baseAddress!, bytes.count) == kIOReturnSuccess
        }
    }

    func close(_ done: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let manager else { return done() }
        input = nil
        onClose = done
        IOHIDManagerCancel(manager)
    }

    private func finishClose() {
        dispatchPrecondition(condition: .onQueue(queue))
        if let manager { IOHIDManagerClose(manager, 0) }
        manager = nil
        devices.removeAll()
        let completion = onClose
        onClose = nil
        completion?()
    }

    // A Bluetooth Micro can combine keyboard and vendor reports on one interface.
    private static func isKeyboard(_ device: IOHIDDevice) -> Bool {
        IOHIDDeviceConformsTo(device, 1, 6) ||
        (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int == 1 &&
         IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int == 6)
    }

    private static var accessGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }
}
