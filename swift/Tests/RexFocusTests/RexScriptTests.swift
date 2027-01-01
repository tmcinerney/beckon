import AppKit
import XCTest
@testable import RexFocus

/// Exercise the exact script in standalone Lua or Rex's runtime. The script
/// sees only the recording fake below, with no reference to a real pane.
@MainActor
final class RexScriptTests: XCTestCase {
    private static var testSource: String {
        fixture + "\n" + RexScript.source + "\n" + assertions
    }

    func testFocusScriptWithRecordingLuaBoundary() async throws {
        guard let executable = ProcessInfo.processInfo.environment["BECKON_TEST_LUA"] else {
            throw XCTSkip("Set BECKON_TEST_LUA to the absolute path of a standalone Lua interpreter.")
        }
        let source = "local function runTest()\n" + Self.testSource + "\nend\nprint(runTest().passed)"
        let data = try await RexProcess(executable: URL(fileURLWithPath: executable)).run(arguments: ["-e", source])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "19\n")
    }

    func testOptionalFocusContractWithIsolatedRecordingServer() async throws {
        guard ProcessInfo.processInfo.environment["BECKON_TEST_REX_DISCOVERY"] == "1" else {
            throw XCTSkip("Opt in on a Mac with Rex running.")
        }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex").first)
        let executable = try XCTUnwrap(app.bundleURL?.appending(path: "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"))
        let data = try await RexProcess(executable: executable).run(arguments: [
            "--autostart=false", "--timeout", "3s", "do", "-e", Self.testSource, "--json"
        ])
        XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: data), ["passed": 19])
    }

    private static let fixture = #"""
    local function exercise(mode)
        local selected,focused = 0,0
        local client = {client_id="test",connection_state="connected",info={kind="app",name="Rex"},
                        principal={kind="peer",transport="unix",pid=44,uid=42}}
        local target = {hostID="host",sessionID="session",windowID="window",blockID="block",program="demo"}
        local verifying = mode=="verify" or mode=="verifyLost" or mode=="verifyMissing"
        local operation = verifying and "verify" or (mode=="check" and "check" or "focus")
        local rex = {args={operation=operation,pid=44,uid=42,clientID="test",target=target}}
        local discovering = mode=="discover" or mode=="discoverUntitled"
        if discovering then rex.args.target=nil; rex.args.operation="discover" end
        function rex.call(method,args)
            if method=="client.list" then
                if mode=="ambiguous" then return {clients={client,client}} end
                if mode=="disconnected" and selected>0 then return {clients={}} end
                return {clients={client}}
            elseif method=="client.inspect" then
                return {actions={{name="session.select",kind="client"}}}
            elseif method=="server.status" then
                return {host_id=mode=="wrongHost" and "remote" or "host"}
            elseif method=="session.list" then
                return {sessions={{session_id="session",label="Example"}}}
            elseif method=="session.attach" then
                assert(args.session_id=="session")
                if mode=="attachFailed" then return nil,"RPC failed" end
                return {}
            elseif method=="session.list_blocks" then
                if mode=="listFailed" then return nil,"RPC failed" end
                if mode=="removed" or mode=="verifyMissing" then return {blocks={}} end
                local moved = mode=="moved" and selected>0
                return {blocks={{placement=mode=="detached" and "detached" or "placed",
                                 block_id="block",window_id=moved and "other" or "window",
                                 creator_name="com.superlogical.terminal",label="Editor"}}}
            elseif method=="block.method" then
                if args.method=="title" then
                    assert(discovering)
                    if mode=="discoverUntitled" then return nil,"Unsupported" end
                    return {title="Shell title"}
                end
                assert(args.method=="program_status")
                if mode=="statusFailed" then return nil,"RPC failed" end
                return {records={{app=mode=="reused" and "different" or "demo",state="done",title="Agent title"}}}
            elseif method=="client.perform" then
                assert(args.action=="session.select" and args.client_id=="test" and
                       args.args.session_id=="session" and args.args.window_id=="window")
                selected=selected+1
                if mode=="denied" then return nil,"Remote Control is off" end
                return {performed_by="test"}
            elseif method=="session.focus_block" then
                assert(selected==1 and args.block_id=="block" and args.session_id=="session")
                focused=focused+1
                return {revision=4}
            elseif method=="session.view" then
                return {active_window_id="window",windows={{window_id="window",
                       focused_block_id=(mode=="unverified" or mode=="verifyLost") and "other" or "block"}}}
            end
            error("Unexpected method: "..method)
        end
        local function run()
    """#

    private static let assertions = #"""
        end
        local result=run()
        if discovering then
            assert(result.count==1 and result.panes[1].label=="Editor")
            assert(result.panes[1].target.label==nil and result.panes[1].target.blockID=="block")
            assert(result.panes[1].programTitle=="Agent title")
            if mode=="discover" then
                assert(result.panes[1].terminalTitle=="Shell title")
            else
                assert(result.panes[1].terminalTitle==nil)
            end
            return "discovered",selected,focused
        end
        return result.problem or (result.focused and "focused" or "checked"),selected,focused
    end
    local cases={
        {"discover","discovered",0,0},{"discoverUntitled","discovered",0,0},
        {"ok","focused",1,1},{"check","checked",0,0},{"denied","refused",1,0},
        {"ambiguous","client",0,0},{"wrongHost","client",0,0},{"detached","missing",0,0},
        {"reused","missing",0,0},{"removed","missing",0,0},{"verifyMissing","verify",0,0},
        {"attachFailed","verify",0,0},{"listFailed","verify",0,0},{"statusFailed","verify",0,0},
        {"moved","verify",1,0},{"disconnected","verify",1,0},
        {"unverified","verify",1,1},{"verify","focused",0,0},{"verifyLost","verify",0,0}
    }
    for _,test in ipairs(cases) do
        local outcome,selections,focuses=exercise(test[1])
        assert(outcome==test[2] and selections==test[3] and focuses==test[4],test[1])
    end
    return {passed=#cases}
    """#
}
