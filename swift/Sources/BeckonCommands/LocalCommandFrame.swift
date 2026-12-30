import Darwin
import Foundation

enum LocalCommandFrame {
    static let requestLimit = 16 * 1024
    static let replyLimit = 1024 * 1024

    // Each half of a connection carries a single big-endian length and payload,
    // followed by EOF. A partial frame or extra bytes cannot invoke a command.
    static func read(from fd: Int32, limit: Int, until deadline: DispatchTime) throws -> Data {
        let header = try readBytes(count: MemoryLayout<UInt32>.size, from: fd, until: deadline)
        let size = Int(UInt32(bigEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        try checkSize(size, limit: limit)
        let data = try readBytes(count: size, from: fd, until: deadline)
        var extra: UInt8 = 0
        let received = try receive(fd, into: &extra, count: 1, until: deadline)
        guard received == 0 else { throw LocalCommandTransportError.invalidFrame }
        return data
    }

    static func write(_ data: Data, to fd: Int32, limit: Int, until deadline: DispatchTime) throws {
        try checkSize(data.count, limit: limit)
        var size = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: &size) { try sendBytes($0, to: fd, until: deadline) }
        try data.withUnsafeBytes { try sendBytes($0, to: fd, until: deadline) }
        guard shutdown(fd, SHUT_WR) == 0 else {
            throw LocalCommandTransportError.systemCall("Finish writing the command message", errno)
        }
    }

    static func checkSize(_ size: Int, limit: Int) throws {
        guard size > 0 else { throw LocalCommandTransportError.invalidFrame }
        guard size <= limit else { throw LocalCommandTransportError.payloadTooLarge(limit) }
    }

    private static func readBytes(count: Int, from fd: Int32, until deadline: DispatchTime) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            guard let start = bytes.baseAddress else { throw LocalCommandTransportError.invalidFrame }
            var offset = 0
            while offset < count {
                let result = try receive(fd, into: start + offset, count: count - offset, until: deadline)
                guard result > 0 else { throw LocalCommandTransportError.invalidFrame }
                offset += result
            }
        }
        return data
    }

    private static func receive(
        _ fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int, until deadline: DispatchTime
    ) throws -> Int {
        while deadline > .now() {
            let result = recv(fd, buffer, count, 0)
            if result >= 0 { return result }
            switch errno {
            case EINTR: continue
            case EAGAIN: try LocalCommandSocket.wait(fd, for: Int16(POLLIN), until: deadline)
            default: throw LocalCommandTransportError.systemCall("Read the command message", errno)
            }
        }
        throw LocalCommandTransportError.timedOut
    }

    private static func sendBytes(_ bytes: UnsafeRawBufferPointer, to fd: Int32, until deadline: DispatchTime) throws {
        guard let start = bytes.baseAddress else { throw LocalCommandTransportError.invalidFrame }
        var offset = 0
        while offset < bytes.count {
            guard deadline > .now() else { throw LocalCommandTransportError.timedOut }
            let result = send(fd, start + offset, bytes.count - offset, 0)
            if result > 0 {
                offset += result
                continue
            }
            guard result < 0 else { throw LocalCommandTransportError.invalidFrame }
            switch errno {
            case EINTR: continue
            case EAGAIN: try LocalCommandSocket.wait(fd, for: Int16(POLLOUT), until: deadline)
            default: throw LocalCommandTransportError.systemCall("Write the command message", errno)
            }
        }
    }
}
