import AppKit
import AppActivation

/// A server selection and macOS bringing a window forward have separate
/// acknowledgements. Neither a delayed activation nor a refusal can replay the tap.
@MainActor
struct RexActivation {
    let stillRunning: () -> Bool
    let isFrontmost: () -> Bool
    let requestActivation: () async throws -> Void
    var pollLimit = 24
    var waitForActivation: () async throws -> Void = { try await Task.sleep(for: .milliseconds(25)) }

    func select(perform: (RexAPI.Operation) async throws -> Void) async throws -> RexSelection {
        try checkProcess()
        try await perform(.focus)
        try checkProcess()
        if isFrontmost() { return .frontmost }

        try await requestActivation()
        for _ in 0..<pollLimit {
            try checkProcess()
            if isFrontmost() { break }
            try await waitForActivation()
        }
        // A reopen event or a separate client may have changed the window.
        // Read back the exact target once. This operation cannot write focus.
        try checkProcess()
        try await perform(.verify)
        try checkProcess()
        return isFrontmost() ? .frontmost : .inBackground
    }

    private func checkProcess() throws {
        try Task.checkCancellation()
        guard stillRunning() else { throw RexProblem.clientChanged }
    }
}

extension RexActivation {
    init(_ running: NSRunningApplication,
         open: @escaping RunningAppActivation.Open = RunningAppActivation.systemOpen) {
        stillRunning = { !running.isTerminated }
        isFrontmost = { NSWorkspace.shared.frontmostApplication == running }
        requestActivation = {
            // On a declined request the pane can still be correct. Let select
            // verify that pane and report the actual frontmost state.
            let outcome = try await RunningAppActivation.request(running, open: open)
            if outcome == .processChanged { throw RexProblem.clientChanged }
        }
    }
}
