import BeckonActions
import XCTest
@testable import RexFocus

private let reviewed = RexClient(id: "client:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", pid: 123)

private func pin(_ index: Int, program: String = "demo") -> RexTarget {
    RexTarget(hostID: "90123456-1234-5678-9012-345678901234",
              sessionID: "session:00123456-1234-5678-9012-345678901234",
              windowID: "window:10123456-1234-5678-9012-345678901234",
              blockID: "block:20123456-1234-5678-9012-34567890123\(index)", program: program)
}

@MainActor
private final class RecordingClient: RexActivityReading {
    var reads: [Set<ActionReference>] = []
    var connected = true

    func discover() async throws -> RexCatalog {
        RexCatalog(client: reviewed, panes: (1...3).map { index in
            RexPane(target: pin(index), session: "Test", window: "Test", state: "idle", focused: false)
        })
    }

    func activitySource(for client: RexClient) throws -> ActionActivitySource {
        XCTAssertEqual(client, reviewed)
        return ActionActivitySource { [self] targets in
            reads.append(targets)
            guard connected else { throw RexProblem.clientChanged }
            // Missing second pane and unsolicited third pane. Neither should be lit.
            return [pin(1).reference: .init(phase: .waiting, focused: true),
                    pin(3).reference: .init(phase: .done, focused: false)]
        }
    }

    func focus(_ target: RexTarget, in client: RexClient) async throws -> RexSelection {
        XCTFail("An activity read requested focus")
        throw RexProblem.unverified
    }
}

@MainActor
final class RexActivityTests: XCTestCase {
    func testOptionalReadOnlyActivityAgainstRunningRex() async throws {
        guard ProcessInfo.processInfo.environment["BECKON_TEST_REX_DISCOVERY"] == "1" else {
            throw XCTSkip("Opt in on a Mac with Rex running.")
        }
        let options = Array(try await RexActions().discover().prefix(6))
        guard !options.isEmpty else {
            throw XCTSkip("No local status-reporting panes available.")
        }
        let sample = try await ActionActivity.read(options)
        XCTAssertFalse(sample.isEmpty, "No visible status from the panes just discovered.")
        XCTAssertTrue(Set(sample.keys).isSubset(of: Set(options.map(\.id))))
        print("Rex status read returned \(sample.count) of \(options.count) requested statuses without focus.")
    }

    func testOneReadPerReviewedClientDeduplicatesKeysAndRejectsOtherTargets() async throws {
        let client = RecordingClient()
        let library = ActionLibrary([RexActions(client)])
        let catalog = try await library.discover()
        let one = try XCTUnwrap(catalog.operations[pin(1).reference])
        let two = try XCTUnwrap(catalog.operations[pin(2).reference])
        let sample = try await ActionActivity.read([one, one, two])
        XCTAssertEqual(sample, [one.id: .init(phase: .waiting, focused: true)])
        XCTAssertEqual(client.reads, [[one.id, two.id]])

        let next = try await library.discover()
        let secondReview = try XCTUnwrap(next.operations[one.id])
        let ambiguous = try await ActionActivity.read([one, secondReview])
        XCTAssertTrue(ambiguous.isEmpty)
        XCTAssertEqual(client.reads.count, 1)
        client.connected = false
        do { _ = try await ActionActivity.read([one]); XCTFail("Stale read") }
        catch { XCTAssertEqual(error as? RexProblem, .clientChanged) }
    }

    func testProviderFailureIsIsolatedAndCancellationDiscardsLateSuccess() async throws {
        let client = RecordingClient()
        let options = try await RexActions(client).discover()
        client.connected = false
        let other = ActionReference(action: ActionID(rawValue: "test.document")!, parameters: ["id": "42"])
        let ready = ActionActivity(phase: .idle, focused: false)
        let source = ActionActivitySource { _ in [other: ready, pin(1).reference: ready] }
        let action = AvailableAction(id: other, detail: "", state: "", help: "", activitySource: source) {
            XCTFail("Executed an action")
            return .completed
        }
        let result = try await ActionActivity.read(options + [action])
        XCTAssertEqual(result, [other: ready])
        let late = ActionActivitySource { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return [other: ready]
        }
        let delayed = AvailableAction(id: other, detail: "", state: "", help: "", activitySource: late) {
            .completed
        }
        let task = Task { try await ActionActivity.read([delayed]) }
        do { _ = try await task.value; XCTFail("Accepted a cancelled sample") }
        catch is CancellationError {}
    }

    func testOneBoundedReadOnlyCLIAndOnlyDocumentedStates() async throws {
        let states = ["working", "blocked", "done", "error", "idle", "future"]
        let phases: [ActionActivity.Phase] = [.running, .waiting, .done, .failed, .idle, .unknown]
        let requested = Set(states.indices.map { pin($0).reference })
        let api = RexAPI { args in
            XCTAssertEqual(args.prefix(5), ["--autostart=false", "--timeout", "3s", "do", "-e"])
            XCTAssertEqual(args[5], RexScript.activity)
            XCTAssertEqual(args.suffix(1), ["--json"])
            for forbidden in ["session.focus_block", "client.perform", "session.select", "session.list\"",
                              "block.read", "block.write", ".label", ".msg", pin(0).blockID] {
                XCTAssertFalse(args[5].contains(forbidden), forbidden)
            }
            struct Request: Decodable {
                let pid: Int32
                let clientID: String
                let targets: [RexTarget]
            }
            let input = try JSONDecoder().decode(Request.self, from: Data(args[7].utf8))
            XCTAssertEqual(input.pid, reviewed.pid)
            XCTAssertEqual(input.clientID, reviewed.id)
            XCTAssertEqual(Set(input.targets.map(\.reference)), requested)
            let rows = try states.indices.map { index in
                let target = String(decoding: try JSONEncoder().encode(pin(index)), as: UTF8.self)
                return #"{"target":\#(target),"state":"\#(states[index])","focused":\#(index == 0)}"#
            }.joined(separator: ",")
            return Data(#"{"clientID":"\#(reviewed.id)","count":6,"rows":[\#(rows)]}"#.utf8)
        }
        let result = try await api.activity(for: requested, in: reviewed)
        for index in phases.indices {
            XCTAssertEqual(result[pin(index).reference], .init(phase: phases[index], focused: index == 0))
        }
    }

    func testClientLossAndStaleOrDuplicateRowsCannotRefresh() async throws {
        let original = pin(0, program: "program-\u{212a}")
        let target = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
        let row = #"{"target":\#(target),"state":"working","focused":true}"#
        let envelope = #"{"clientID":"\#(reviewed.id)","count":1,"rows":[\#(row)]}"#
        let ids: Set = [original.reference, pin(2).reference]
        for bad in ["{}", #"{"problem":"client"}"#,
                    envelope.replacingOccurrences(of: reviewed.id, with: "other"),
                    envelope.replacingOccurrences(of: original.program, with: "program-K"),
                    envelope.replacingOccurrences(of: original.blockID, with: pin(3).blockID),
                    envelope.replacingOccurrences(of: original.hostID, with: "elsewhere"),
                    envelope.replacingOccurrences(of: original.windowID, with: "window:other"),
                    envelope.replacingOccurrences(of: original.sessionID, with: "session:other"),
                    #"{"clientID":"\#(reviewed.id)","count":2,"rows":[\#(row),\#(row)]}"#] {
            let api = RexAPI { _ in Data(bad.utf8) }
            do { _ = try await api.activity(for: ids, in: reviewed); XCTFail("Accepted corrupt reply") }
            catch is RexProblem {}
        }
        let unavailable = RexAPI { _ in Data(#"{"clientID":"\#(reviewed.id)","count":0}"#.utf8) }
        let missing = try await unavailable.activity(for: ids, in: reviewed)
        XCTAssertTrue(missing.isEmpty)
        let timeout = RexAPI { _ in throw RexProblem.timeout }
        do { _ = try await timeout.activity(for: ids, in: reviewed); XCTFail("Accepted timeout") }
        catch { XCTAssertEqual(error as? RexProblem, .timeout) }
    }
}

extension RexActivityTests {
    /// Optional standalone Lua interpreter. No Rex executable, server or app is needed.
    func testActivityScriptWithRecordingLuaBoundary() async throws {
        guard let executable = ProcessInfo.processInfo.environment["BECKON_TEST_LUA"] else {
            throw XCTSkip("Set BECKON_TEST_LUA to the absolute path of a standalone Lua interpreter.")
        }
        let script = #"""
        local function scenario(mode)
            local client = {client_id="client",connection_state="connected",info={kind="app",name="Rex"},
                            principal={kind="peer",transport="unix",pid=44,uid=42}}
            local function pin(block)
                return {hostID="host",sessionID="session",windowID="window",blockID=block,program="demo"}
            end
            local rex = {args={pid=44,uid=42,clientID="client",targets={pin("one"),pin("two")}}}
            local lists,views,reads = 0,0,0
            local function block(id)
                return {creator_name="com.superlogical.terminal",block_id=id,window_id="window",placement="placed"}
            end
            function rex.call(method,args)
                if method=="client.list" then
                    if mode=="lost" and reads>0 then return {clients={}} end
                    return {clients={client}}
                elseif method=="server.status" then return {host_id="host"}
                elseif method=="session.attach_all" then
                    assert(args.event_scope=="session")
                    return {}
                end
                assert(args.session_id=="session")
                if method=="session.list_blocks" then
                    lists=lists+1
                    local second=block("two")
                    if mode=="moved" then second.window_id="other" end
                    return {blocks={block("one"),second,block("ignored")}}
                elseif method=="session.view" then
                    views=views+1
                    return {active_window_id="window",windows={{window_id="window",focused_block_id="one"}}}
                elseif method=="block.method" then
                    assert(args.method=="program_status" and args.block_id~="ignored")
                    reads=reads+1
                    local row={state="working",app="demo",msg="must not escape"}
                    if args.block_id=="two" then
                        if mode=="changed" then row.effective_app="other" end
                        if mode=="multiple" then return {records={row,row}} end
                        if mode=="missing" then return nil,"gone" end
                    end
                    return {records={row}}
                end
                error("Unexpected method "..method)
            end
            local function refresh()
        """# + "\n" + RexScript.activity + "\n" + #"""
            end
            local sample = refresh()
            assert(lists==1 and views==1 and reads==(mode=="moved" and 1 or 2))
            if mode=="lost" then assert(sample.problem=="client" and sample.rows==nil); return end
            assert(sample.count==(mode=="ok" and 2 or 1))
            assert(sample.rows[1].focused and sample.rows[1].state=="working" and not sample.rows[1].msg)
            if mode=="ok" then assert(sample.rows[2].focused==false) end
        end
        for _,mode in ipairs({"ok","lost","moved","changed","multiple","missing"}) do scenario(mode) end
        print("passed")
        """#
        let data = try await RexProcess(executable: URL(fileURLWithPath: executable)).run(arguments: ["-e", script])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "passed\n")
    }
}
