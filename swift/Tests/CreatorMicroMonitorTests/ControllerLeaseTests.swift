import Darwin
import Foundation
import XCTest
@testable import CreatorMicroMonitor

final class ControllerLeaseTests: XCTestCase {
    func testOnlyOneLocalListenerCanOwnThePadUntilRelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("owner")
        var first = ControllerLease(url: url)
        XCTAssertNotNil(first)
        XCTAssertNil(ControllerLease(url: url))
        first = nil
        XCTAssertNotNil(ControllerLease(url: url))
        let alias = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        XCTAssertNil(ControllerLease(url: alias))
        XCTAssertNil(ControllerLease(url: root))
    }

    func testLocalExecutableBlocksWhenItsSocketIsMissingOrUsesAnotherRuntimeDirectory() {
        let previewPaths = ControllerPresence.socketPaths(
            environment: ["XDG_RUNTIME_DIR": "/preview"], home: "/fixture"
        )
        let daemonPaths = ControllerPresence.socketPaths(
            environment: ["XDG_RUNTIME_DIR": "/daemon"], home: "/fixture"
        )
        let customSocket = "/daemon/beckon.sock"
        XCTAssertTrue(daemonPaths.contains(customSocket))
        XCTAssertFalse(previewPaths.contains(customSocket))
        XCTAssertTrue(ControllerPresence.detected(
            knownApp: { false }, knownSocket: { previewPaths.contains(customSocket) }, localExecutable: { true }
        ))
    }

    func testSameUserMetadataMatchesTheExactLiveExecutable() {
        let selfPID: pid_t = 100
        let own = process(selfPID, "beckon")
        let zombie = process(200, "beckon", state: Int8(SZOMB))
        let preview = process(300, "beckon-preview")
        let other = process(400, "my-beckon")
        let normal = process(500, "beckon")

        XCTAssertEqual(ControllerPresence.daemonPresent(in: [own, zombie, preview, other], currentPID: selfPID), false)
        XCTAssertEqual(ControllerPresence.daemonPresent(in: [own, normal], currentPID: selfPID), true)
        XCTAssertNil(ControllerPresence.daemonPresent(in: [other], currentPID: selfPID))
    }

    func testProcessQueryFailureBlocksAndExistingSignalsShortCircuit() {
        let unexpectedQuery = { () -> Bool? in
            XCTFail("An existing controller signal should skip process discovery")
            return nil
        }
        XCTAssertTrue(ControllerPresence.detected(knownApp: { true }, knownSocket: { false },
                                                  localExecutable: unexpectedQuery))
        XCTAssertTrue(ControllerPresence.detected(knownApp: { false }, knownSocket: { true },
                                                  localExecutable: unexpectedQuery))
        XCTAssertTrue(ControllerPresence.detected(knownApp: { false }, knownSocket: { false },
                                                  localExecutable: { nil }))
        XCTAssertFalse(ControllerPresence.detected(knownApp: { false }, knownSocket: { false },
                                                   localExecutable: { false }))
    }

    private func process(_ pid: pid_t, _ command: String, state: Int8 = Int8(SRUN)) -> kinfo_proc {
        var entry = kinfo_proc()
        entry.kp_proc.p_pid = pid
        entry.kp_proc.p_stat = state
        withUnsafeMutableBytes(of: &entry.kp_proc.p_comm) { buffer in
            buffer.copyBytes(from: command.utf8.prefix(buffer.count - 1))
        }
        return entry
    }
}
