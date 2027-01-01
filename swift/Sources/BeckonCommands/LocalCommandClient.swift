import Darwin
import Foundation

package enum LocalCommandClient {
    package static func send(_ data: Data, directory: URL? = nil) throws -> Data {
        try LocalCommandFrame.checkSize(data.count, limit: LocalCommandFrame.requestLimit)
        let deadline = DispatchTime.now() + .seconds(22)
        let endpoint = try LocalCommandEndpoint(directory: directory, create: false)
        defer { close(endpoint.directory) }
        guard let status = try endpoint.socketStatus() else { throw LocalCommandTransportError.unavailable }
        guard status.st_mode & 0o7777 == 0o600 else { throw LocalCommandTransportError.unsafeEndpoint }

        let fd = try LocalCommandSocket.open()
        defer { close(fd) }
        if LocalCommandSocket.connect(fd, to: endpoint.address) != 0 {
            switch errno {
            case ENOENT, ECONNREFUSED: throw LocalCommandTransportError.unavailable
            case EINPROGRESS, EINTR: try finishConnecting(fd, until: deadline)
            default: throw LocalCommandTransportError.systemCall("Connect to Beckon's command socket", errno)
            }
        }
        try LocalCommandSocket.verifyPeer(fd)
        try LocalCommandFrame.write(data, to: fd, limit: LocalCommandFrame.requestLimit, until: deadline)
        return try LocalCommandFrame.read(from: fd, limit: LocalCommandFrame.replyLimit, until: deadline)
    }

    private static func finishConnecting(_ fd: Int32, until deadline: DispatchTime) throws {
        try LocalCommandSocket.wait(fd, for: Int16(POLLOUT), until: deadline)
        var code: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else {
            throw LocalCommandTransportError.systemCall("Check Beckon's command connection", errno)
        }
        switch code {
        case 0: return
        case ENOENT, ECONNREFUSED: throw LocalCommandTransportError.unavailable
        default: throw LocalCommandTransportError.systemCall("Connect to Beckon's command socket", code)
        }
    }
}
