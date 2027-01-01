import BeckonActions
import Foundation
import XCTest
@testable import RexFocus

private let client = RexClient(id: "client:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", pid: 123)
private let target = RexTarget(hostID: "90123456-1234-5678-9012-345678901234",
                               sessionID: "session:00123456-1234-5678-9012-345678901234",
                               windowID: "window:10123456-1234-5678-9012-345678901234",
                               blockID: "block:20123456-1234-5678-9012-345678901234",
                               program: "sample-agent")
private func stub(_ json: String) -> RexAPI { RexAPI { _ in Data(json.utf8) } }

@MainActor
final class RexAPITests: XCTestCase {
    func testIntentAndIdentityTravelAsData() async throws {
        let pin = String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
        let api = RexAPI { args in
            XCTAssertEqual(args.prefix(5), ["--autostart=false", "--timeout", "3s", "do", "-e"])
            XCTAssertEqual(args[5], RexScript.source)
            XCTAssertFalse(args[5].contains(target.blockID))
            XCTAssertEqual(args[6], "--args")
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(args[7].utf8)) as? [String: Any])
            XCTAssertEqual(json["operation"] as? String, "focus")
            XCTAssertEqual(json["pid"] as? Int32, client.pid)
            XCTAssertEqual(json["clientID"] as? String, client.id)
            XCTAssertEqual((json["target"] as? [String: String])?["blockID"], target.blockID)
            return Data(#"{"clientID":"\#(client.id)","focused":\#(pin)}"#.utf8)
        }
        try await api.perform(.focus, target: target, client: client)
        XCTAssertEqual(target.title, "Sample Agent")
    }

    func testCatalogAndReadbackFailClosed() async throws {
        let empty = try await stub(#"{"clientID":"\#(client.id)","count":0}"#).discover(pid: client.pid)
        XCTAssertEqual(empty, RexCatalog(client: client, panes: []))
        let pin = String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
        let row = #"{"session":"Work","window":"Two","target":\#(pin),"state":"done","focused":true}"#
        let catalog = try await stub(#"{"clientID":"\#(client.id)","panes":[\#(row)],"count":1}"#).discover(pid: 123)
        XCTAssertEqual(catalog.panes.first?.target, target)
        for bad in ["{}", "not JSON", #"{"clientID":"broken","count":0}"#,
                    #"{"clientID":"\#(client.id)","panes":[\#(row),\#(row)],"count":2}"#] {
            do { _ = try await stub(bad).discover(pid: 123); XCTFail("Accepted a bad catalog") }
            catch { XCTAssertEqual(error as? RexProblem, .invalidResponse) }
        }
        for (reply, expected): (String, RexProblem) in [
            (#"{"clientID":"\#(client.id)","checked":\#(pin)}"#, .unverified),
            (#"{"clientID":"other","focused":\#(pin)}"#, .unverified),
            (#"{"problem":"client"}"#, .clientChanged), (#"{"problem":"missing"}"#, .unverified),
            (#"{"problem":"missing","clientID":"other"}"#, .unverified),
            (#"{"problem":"missing","clientID":"\#(client.id)"}"#, .missing),
            (#"{"problem":"unsupported"}"#, .unsupported), (#"{"problem":"verify"}"#, .unverified),
            (#"{"problem":"refused","detail":"Remote Control is off."}"#, .refused("Remote Control is off.")),
            (#"{"problem":"other"}"#, .invalidResponse)
        ] {
            do { try await stub(reply).perform(.focus, target: target, client: client); XCTFail("False positive") }
            catch { XCTAssertEqual(error as? RexProblem, expected) }
        }
    }

    func testFocusReadbackRequiresTheOriginalProgramBytes() async throws {
        let saved = RexTarget(hostID: target.hostID, sessionID: target.sessionID, windowID: target.windowID,
                              blockID: target.blockID, program: "program-\u{212a}")
        let pin = String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
            .replacingOccurrences(of: target.program, with: "program-K")
        let reply = #"{"clientID":"\#(client.id)","focused":\#(pin)}"#
        do {
            try await stub(reply).perform(.verify, target: saved, client: client)
            XCTFail("A different program was accepted")
        } catch {
            XCTAssertEqual(error as? RexProblem, .unverified)
        }
    }

    func testProcessHasBoundedTimeAndOutput() async throws {
        let echo = RexProcess(executable: URL(filePath: "/bin/echo"))
        let output = try await echo.run(arguments: ["literal $(nothing)"])
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "literal $(nothing)\n")
        let clock = RexProcess(executable: URL(filePath: "/bin/sleep"), timeout: .milliseconds(60))
        do { _ = try await clock.run(arguments: ["3"]); XCTFail("Not timed out") }
        catch { XCTAssertEqual(error as? RexProblem, .timeout) }
        let noisy = RexProcess(executable: URL(filePath: "/usr/bin/yes"), outputLimit: 1024)
        do { _ = try await noisy.run(arguments: []); XCTFail("Unbounded") }
        catch { XCTAssertEqual(error as? RexProblem, .invalidResponse) }
        let task = Task { try await clock.run(arguments: ["3"]) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Not cancelled") } catch is CancellationError {}
    }

    func testRexProcessPreservesTheEnvironmentAllowlist() async throws {
        let program = RexProcess(executable: URL(filePath: "/usr/bin/env"))
        let raw = try await program.run(arguments: [])
        let child = Set(String(decoding: raw, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap {
            $0.split(separator: "=", maxSplits: 1).first.map(String.init)
        })
        let allowed = Set(["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "XDG_CONFIG_HOME", "XDG_STATE_HOME",
                           "XDG_DATA_HOME", "XDG_RUNTIME_DIR"])
        XCTAssertEqual(child, Set(ProcessInfo.processInfo.environment.keys).intersection(allowed))
    }

    func testOptionalReadOnlyDiscoveryAgainstRunningRex() async throws {
        guard ProcessInfo.processInfo.environment["BECKON_TEST_REX_DISCOVERY"] == "1" else {
            throw XCTSkip("Opt in on a Mac with Rex running.")
        }
        let catalog = try await LocalRex().discover()
        XCTAssertFalse(catalog.client.id.isEmpty)
        XCTAssertTrue(catalog.panes.allSatisfy { $0.target.isValid })
        print("Rex discovered \(catalog.panes.count) local panes with agent status.")
    }
}
