import Darwin
import Foundation
import Testing
@testable import BeckonCommands

struct LocalCommandTransportTests {
    @Test func roundTripUsesPrivateSocketAndCanRestartImmediately() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpointDirectory = directory.appendingPathComponent("endpoint")
        let request = Data(repeating: 0x3a, count: LocalCommandFrame.requestLimit)
        let replyPadding = Data(repeating: 0x5c, count: LocalCommandFrame.replyLimit - request.count)
        let server = try LocalCommandServer(directory: endpointDirectory) { $0 + replyPadding }
        defer { server.stop() }

        let endpoint = try LocalCommandEndpoint(directory: endpointDirectory, create: false)
        defer { close(endpoint.directory) }
        let status = try #require(try endpoint.socketStatus())
        #expect(status.st_mode & 0o7777 == 0o600)
        #expect(status.st_uid == geteuid())
        #expect(throws: LocalCommandTransportError.alreadyListening) {
            try LocalCommandServer(directory: endpointDirectory) { $0 }
        }
        let response = try await send(request, to: endpointDirectory)
        #expect(response == request + replyPadding)

        server.stop()
        #expect(try endpoint.socketStatus() == nil)
        #expect(throws: LocalCommandTransportError.unavailable) {
            try LocalCommandClient.send(request, directory: endpointDirectory)
        }
        let replacement = try LocalCommandServer(directory: endpointDirectory) { $0 }
        defer { replacement.stop() }
        // Stopping an old server again cannot remove its replacement.
        server.stop()
        #expect(try await send(request, to: endpointDirectory) == request)
    }

    @Test func dropsTruncatedOversizedEmptyAndTrailingFrames() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let invocations = InvocationCount()
        let server = try LocalCommandServer(directory: directory) { request in
            await invocations.increment()
            return request
        }
        defer { server.stop() }

        for malformed in [
            [0x00, 0x00, 0x00],
            [0x00, 0x00, 0x00, 0x00],
            [0x00, 0x00, 0x40, 0x01],
            [0x00, 0x00, 0x00, 0x02, 0x41],
            [0x00, 0x00, 0x00, 0x01, 0x41, 0x42],
        ] as [[UInt8]] {
            let fd = try connect(to: directory)
            defer { close(fd) }
            try write(malformed, to: fd)
            // Invalid length headers can cause immediate close.
            shutdown(fd, SHUT_WR)
            try expectPeerClosed(fd, within: .seconds(3))
        }

        let request = Data("valid".utf8)
        #expect(try await send(request, to: directory) == request)
        #expect(await invocations.value == 1)
        #expect(throws: LocalCommandTransportError.payloadTooLarge(LocalCommandFrame.requestLimit)) {
            try LocalCommandClient.send(Data(count: LocalCommandFrame.requestLimit + 1), directory: directory)
        }
    }

    @Test func stalledPartialFrameTimesOutAndReleasesConnectionSlot() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try LocalCommandServer(directory: directory) { $0 }
        defer { server.stop() }
        let fd = try connect(to: directory)
        defer { close(fd) }
        try write([0x00], to: fd)
        try expectPeerClosed(fd, within: .seconds(4))

        let request = Data("after timeout".utf8)
        #expect(try await send(request, to: directory) == request)
    }

    @Test(.timeLimit(.minutes(1))) func stopFromMainActorCancelsHandlerAndReleasesClient() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Bool>.makeStream()
        let server = try LocalCommandServer(directory: directory) { request in
            started.continuation.yield(())
            started.continuation.finish()
            try? await Task.sleep(for: .seconds(5))
            finished.continuation.yield(Task.isCancelled)
            finished.continuation.finish()
            return request
        }
        defer { server.stop() }

        let fd = try connect(to: directory)
        defer { close(fd) }
        try LocalCommandFrame.write(Data([0x41]), to: fd, limit: 1, until: .now() + .seconds(1))
        await started.stream.first { _ in true }
        await MainActor.run { server.stop() }
        try expectPeerClosed(fd, within: .seconds(1))
        #expect(await finished.stream.first { _ in true } == true)
    }

    @Test func rejectsInsecurePathsWithoutChangingThem() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandServer(directory: link) { $0 }
        }
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandClient.send(Data([0x41]), directory: link)
        }
        let nested = link.appendingPathComponent("nested")
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandServer(directory: nested) { $0 }
        }
        #expect(!FileManager.default.fileExists(atPath: nested.path))

        let file = directory.appendingPathComponent("command.sock")
        let existing = Data("keep this".utf8)
        try existing.write(to: file)
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandServer(directory: directory) { $0 }
        }
        #expect(try Data(contentsOf: file) == existing)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: link)
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandServer(directory: directory) { $0 }
        }
        #expect(throws: LocalCommandTransportError.unsafeEndpoint) {
            try LocalCommandClient.send(Data([0x41]), directory: directory)
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == link.path)
    }

    @Test func preservesUnknownSocketWithFullListenQueue() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = try LocalCommandEndpoint(directory: directory, create: false)
        defer { close(endpoint.directory) }
        var clients: [Int32] = []
        defer { for client in clients { close(client) } }
        try withExternalListener(endpoint) {
            var refused = false
            for _ in 0..<32 {
                let client = try LocalCommandSocket.open()
                clients.append(client)
                if LocalCommandSocket.connect(client, to: endpoint.address) != 0 {
                    try #require(errno == ECONNREFUSED)
                    refused = true
                    break
                }
            }
            try #require(refused)
            let before = try #require(try endpoint.socketStatus())
            #expect(throws: LocalCommandTransportError.alreadyListening) {
                try LocalCommandServer(directory: directory) { $0 }
            }
            let after = try #require(try endpoint.socketStatus())
            #expect(before.st_ino == after.st_ino)
        }
        #expect(throws: LocalCommandTransportError.alreadyListening) {
            try LocalCommandServer(directory: directory) { $0 }
        }
    }

    @Test func recoversStaleSocketPreviouslyPublishedByBeckon() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = try LocalCommandEndpoint(directory: directory, create: false)
        defer { close(endpoint.directory) }
        try leaveStaleBeckonEndpoint(endpoint)

        let server = try LocalCommandServer(directory: directory) { $0 }
        defer { server.stop() }
        let request = Data("stale socket recovered".utf8)
        #expect(try await send(request, to: directory) == request)
    }

    private func makeDirectory() throws -> URL {
        var path = Array("/tmp/beckon-command.XXXXXX".utf8CString)
        return try path.withUnsafeMutableBufferPointer { buffer in
            let template = try #require(buffer.baseAddress)
            let directory = try #require(mkdtemp(template))
            return URL(fileURLWithFileSystemRepresentation: directory, isDirectory: true, relativeTo: nil)
        }
    }

    private func send(_ data: Data, to directory: URL) async throws -> Data {
        try await Task.detached { try LocalCommandClient.send(data, directory: directory) }.value
    }

    private func connect(to directory: URL) throws -> Int32 {
        let endpoint = try LocalCommandEndpoint(directory: directory, create: false)
        defer { close(endpoint.directory) }
        let fd = try LocalCommandSocket.open()
        do {
            try #require(LocalCommandSocket.connect(fd, to: endpoint.address) == 0)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func write(_ data: [UInt8], to fd: Int32) throws {
        try data.withUnsafeBytes {
            try #require(Darwin.send(fd, $0.baseAddress, $0.count, 0) == $0.count)
        }
    }

    private func expectPeerClosed(_ fd: Int32, within timeout: DispatchTimeInterval) throws {
        try LocalCommandSocket.wait(fd, for: Int16(POLLIN), until: .now() + timeout)
        var byte: UInt8 = 0
        let result = recv(fd, &byte, 1, 0)
        #expect(result == 0 || (result == -1 && errno == ECONNRESET))
    }

    private func withExternalListener(_ endpoint: LocalCommandEndpoint, body: () throws -> Void) throws {
        let fd = try LocalCommandSocket.open()
        defer { close(fd) }
        try LocalCommandSocket.bind(fd, to: endpoint.address)
        try endpoint.makeSocketPrivate()
        try #require(listen(fd, 4) == 0)
        try body()
    }

    private func leaveStaleBeckonEndpoint(_ endpoint: LocalCommandEndpoint) throws {
        let name = ".stale"
        let fd = try LocalCommandSocket.open()
        defer { close(fd) }
        try LocalCommandSocket.bind(fd, to: endpoint.address(for: name))
        let status = try #require(try endpoint.socketStatus(named: name))
        try endpoint.makeSocketPrivate(named: name)
        try #require(listen(fd, 4) == 0)
        try endpoint.publishSocket(named: name, matching: status)
    }
}

private actor InvocationCount {
    private(set) var value = 0
    func increment() { value += 1 }
}
