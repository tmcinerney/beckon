import Darwin
import Foundation
import os

/// Runs a single explicit executable off the caller’s actor. Providers supply
/// the entire environment, arguments and limits for each invocation.
package struct BoundedProcess: Sendable {
    package enum Failure: Error {
        case launch, timeout, invalidResponse
    }

    package enum Shutdown: Sendable {
        case terminate, kill
    }

    private let executable: URL
    private let directory: URL
    private let environment: [String: String]
    private let timeout: Duration
    private let outputLimit: Int
    private let shutdown: Shutdown

    package init(executable: URL, directory: URL, environment: [String: String],
                 timeout: Duration, outputLimit: Int, shutdown: Shutdown) {
        self.executable = executable
        self.directory = directory
        self.environment = environment
        self.timeout = timeout
        self.outputLimit = outputLimit
        self.shutdown = shutdown
    }

    package func run(arguments: [String]) async throws -> Data {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                DispatchQueue.global(qos: .userInitiated).async {
                    result.resume(with: Result {
                        try execute(arguments) { cancelled.withLock { $0 } }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func execute(_ arguments: [String], cancelled: () -> Bool) throws -> Data {
        let deadline = ContinuousClock.now + timeout
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard !cancelled() else { throw CancellationError() }
        do { try process.run() } catch { throw Failure.launch }
        defer {
            stopIfRunning(process)
            try? pipe.fileHandleForReading.close()
        }

        // Drain while the process runs. Waiting for exit before reading can
        // deadlock a full pipe. Polling bounds cancellation even on a silent peer.
        var output = Data()
        var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var ended = false
        while !ended || process.isRunning {
            guard !cancelled() else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            if ended { usleep(2_000); continue }
            let ready = poll(&descriptor, 1, 25)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw Failure.invalidResponse }
            let count = Darwin.read(descriptor.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= outputLimit - output.count else { throw Failure.invalidResponse }
            if count == 0 { ended = true } else { output.append(buffer, count: count) }
        }
        guard process.terminationStatus == 0 else { throw Failure.invalidResponse }
        return output
    }

    private func stopIfRunning(_ process: Process) {
        guard process.isRunning else { return }
        if shutdown == .terminate {
            process.terminate()
            let grace = ContinuousClock.now + .milliseconds(25)
            while process.isRunning && ContinuousClock.now < grace { usleep(2_000) }
        }
        guard process.isRunning else { return }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        // Foundation reaps the launched child. Give its exit notification a
        // bounded interval without holding the caller in waitUntilExit().
        let grace = ContinuousClock.now + .milliseconds(25)
        while process.isRunning && ContinuousClock.now < grace { usleep(2_000) }
    }
}
