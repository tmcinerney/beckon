import Darwin
import Foundation

package final class LocalCommandServer: Sendable {
    private let listener: LocalCommandListener

    package init(directory: URL? = nil, handle: @escaping @MainActor @Sendable (Data) async -> Data) throws {
        listener = try LocalCommandListener(directory: directory, handle: handle)
    }

    package func stop() { listener.stop() }

    deinit { listener.stop() }
}

private final class LocalCommandListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "beckon.local-commands")
    private let source: DispatchSourceRead
    private let endpoint: LocalCommandEndpoint
    private let socketStatus: stat
    private let handle: @MainActor @Sendable (Data) async -> Data

    // stop() can run on the main actor while the queue polls an open connection.
    // Shutdown wakes that poll. Only the queue closes the accepted descriptor.
    private let lifecycle = NSLock()
    private var stopped = false
    private var connection: Int32?
    private var handler: Task<Void, Never>?

    // Only the serial queue changes source suspension or the request timer.
    private var suspended = false
    private var timer: DispatchWorkItem?

    init(directory: URL?, handle: @escaping @MainActor @Sendable (Data) async -> Data) throws {
        let endpoint = try LocalCommandEndpoint(directory: directory, create: true)
        let fd: Int32
        do {
            (fd, socketStatus) = try Self.startListening(endpoint)
        } catch {
            close(endpoint.directory)
            throw error
        }
        self.endpoint = endpoint
        self.handle = handle
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.acceptRequest(on: fd) }
        source.activate()
    }

    func stop() {
        let result = lifecycle.withLock {
            guard !stopped else { return (changed: false, handler: nil as Task<Void, Never>?) }
            stopped = true
            if let connection { shutdown(connection, SHUT_RDWR) }
            _ = try? endpoint.removeSocket(matching: socketStatus)
            close(endpoint.directory)
            return (changed: true, handler: handler)
        }
        guard result.changed else { return }
        result.handler?.cancel()
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            closeConnection()
            source.cancel()
            resumeAccepting()
        }
    }

    private static func startListening(_ endpoint: LocalCommandEndpoint) throws -> (Int32, stat) {
        try endpoint.acquireListenerLease()
        if let existing = try endpoint.socketStatus() {
            guard try endpoint.ownsSocket(existing) else { throw LocalCommandTransportError.alreadyListening }
            guard try endpoint.removeSocket(matching: existing) else {
                throw LocalCommandTransportError.unsafeEndpoint
            }
        }

        let staging = "." + UUID().uuidString.prefix(8)
        let address = try endpoint.address(for: staging)
        let fd = try LocalCommandSocket.open()
        var bound: stat?
        do {
            try LocalCommandSocket.bind(fd, to: address)
            guard let status = try endpoint.socketStatus(named: staging) else {
                throw LocalCommandTransportError.unsafeEndpoint
            }
            bound = status
            try endpoint.makeSocketPrivate(named: staging)
            guard listen(fd, 8) == 0 else {
                throw LocalCommandTransportError.systemCall("Listen on the command socket", errno)
            }
            try endpoint.publishSocket(named: staging, matching: status)
            return (fd, status)
        } catch {
            if let bound { _ = try? endpoint.removeSocket(named: staging, matching: bound) }
            close(fd)
            throw error
        }
    }

    private func acceptRequest(on listener: Int32) {
        let fd = lifecycle.withLock {
            guard !stopped else { return Int32(-1) }
            let accepted = accept(listener, nil, nil)
            if accepted >= 0 { connection = accepted }
            return accepted
        }
        guard fd >= 0 else { return }
        source.suspend()
        suspended = true

        let request: Data
        do {
            try LocalCommandSocket.configure(fd)
            try LocalCommandSocket.verifyPeer(fd)
            request = try LocalCommandFrame.read(from: fd, limit: LocalCommandFrame.requestLimit,
                                                 until: .now() + .seconds(2))
        } catch {
            closeConnection()
            resumeAccepting()
            return
        }

        let deadline = DispatchTime.now() + .seconds(20)
        let started = lifecycle.withLock {
            guard !stopped else { return false }
            handler = Task { @MainActor [weak self, handle] in
                let reply = if !Task.isCancelled, self?.isRunning() == true {
                    await handle(request)
                } else {
                    nil as Data?
                }
                self?.queue.async { [weak self] in self?.finish(reply, before: deadline) }
            }
            return true
        }
        guard started else {
            closeConnection()
            resumeAccepting()
            return
        }

        let timer = DispatchWorkItem { [weak self] in self?.expire() }
        self.timer = timer
        queue.asyncAfter(deadline: deadline, execute: timer)
    }

    private func isRunning() -> Bool {
        lifecycle.withLock { !stopped }
    }

    private func finish(_ reply: Data?, before deadline: DispatchTime) {
        timer?.cancel()
        timer = nil
        if let reply, deadline > .now(), let fd = lifecycle.withLock({ stopped ? nil : connection }) {
            try? LocalCommandFrame.write(reply, to: fd, limit: LocalCommandFrame.replyLimit,
                                         until: .now() + .seconds(2))
        }
        closeConnection()
        lifecycle.withLock { handler = nil }
        resumeAccepting()
    }

    private func expire() {
        closeConnection()
        let active = lifecycle.withLock { handler }
        active?.cancel()
        // A cancelled application operation may still be unwinding. Keep one
        // request in flight until the handler returns.
    }

    private func closeConnection() {
        lifecycle.withLock {
            if let connection { close(connection) }
            connection = nil
        }
    }

    private func resumeAccepting() {
        guard suspended else { return }
        suspended = false
        source.resume()
    }
}
