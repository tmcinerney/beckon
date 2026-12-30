import Foundation
import XCTest
@testable import RexFocus

@MainActor
final class RemoteRexScriptTests: XCTestCase {
    func testReadPathsCannotPerformSelection() {
        for script in [RexScript.computers, RexScript.remoteDiscovery, RexScript.remoteActivity] {
            for forbidden in ["client.perform", "session.focus_block", "rex.exec", "session.new", "client.host.connect"] {
                XCTAssertFalse(script.contains(forbidden))
            }
        }
    }

    func testTwoViewersAndRefusedFocusWithStandaloneLua() async throws {
        guard let executable = ProcessInfo.processInfo.environment["BECKON_TEST_LUA"] else {
            throw XCTSkip("Set BECKON_TEST_LUA to the absolute path of a standalone Lua interpreter.")
        }
        let script = #"""
        local function scenario(mode)
            local function viewer(id, label, pid)
                return {client_id=id,connection_state="connected",session_ids={"session"},
                        info={kind="app",name="Rex",label=label,version="1",platform="macos"},
                        principal={kind="peer",transport="unix",uid=42,pid=pid}}
            end
            -- The other viewer has the same PID as the local GUI.
            local other,origin = viewer("other","desktop",44),viewer("reviewed","air",55)
            if mode=="ambiguous" then other.info.label="air" end
            if mode=="disconnected" then origin.connection_state="lost" end
            if mode=="detached" then origin.session_ids={} end
            if mode=="refreshed" then origin.client_id="new" end
            local target = {hostID="host",sessionID="session",windowID="window",blockID="block",program="demo"}
            local request = {operation="focus",uid=42,pid=44,clientID="reviewed",target=target,
                             remote={label="air",version="1",localHost="local",expectedHost="host"}}
            if mode=="wrongHost" then request.remote.expectedHost="different" end
            if mode=="wrongPin" then target.hostID="different" end
            if mode=="discover" then request.operation="discover"; request.target=nil; request.clientID=nil end
            if mode=="activity" then request.target=nil; request.targets={target} end
            local selected,focused = 0,0
            local rex = {args=request}
            function rex.call(method,args)
                if method=="client.list" then return {clients={other,origin}}
                elseif method=="server.status" then return {host_id=mode=="local" and "local" or "host"}
                elseif method=="client.inspect" then
                    assert(args.client_id=="reviewed")
                    return {actions={{name="session.select",kind="client"}}}
                elseif method=="session.attach_all" then
                    assert(args.event_scope=="session")
                    return {}
                elseif method=="session.list" then
                    return {sessions={{session_id="other"},{session_id="session",label="Session"}}}
                elseif method=="session.list_blocks" then
                    assert(args.session_id=="session")
                    local moved = (mode=="moved" and selected>0) or (mode=="movedAtWrite" and focused>0)
                    return {blocks={{placement="placed",creator_name="com.superlogical.terminal",
                        block_id="block",window_id=moved and "other" or "window"}}}
                elseif method=="block.method" then
                    assert(args.method=="program_status" and args.block_id=="block")
                    return {records={{app=mode=="replaced" and "other" or "demo",state="working"}}}
                elseif method=="client.perform" then
                    assert(args.client_id=="reviewed" and args.action=="session.select")
                    assert(args.args.session_id=="session" and args.args.window_id=="window")
                    selected=selected+1
                    if mode=="declined" then return nil,{message="Remote Control is off"} end
                    if mode=="lost" then origin.session_ids={} end
                    if mode=="reconnected" then origin.client_id="new" end
                    return {performed_by=mode=="wrongAck" and "other" or "reviewed"}
                elseif method=="session.focus_block" then
                    assert(selected==1 and args.session_id=="session" and args.block_id=="block")
                    focused=focused+1
                    return {}
                elseif method=="session.view" then
                    assert(args.session_id=="session")
                    local current = mode=="alreadySelected" or (focused>0 and mode~="stolen")
                    return {active_window_id="window",windows={{window_id="window",
                            focused_block_id=current and "block" or "other"}}}
                end
                error("Unexpected Rex method "..method)
            end
            local function run()
                if mode=="discover" then
        """# + "\n" + RexScript.remoteDiscovery + "\n" + #"""
                elseif mode=="activity" then
        """# + "\n" + RexScript.remoteActivity + "\n" + #"""
                else
        """# + "\n" + RexScript.remoteSelection + "\n" + #"""
                end
            end
            local result = run()
            if mode=="discover" then
                assert(result.count==1 and result.panes[1].target.hostID=="host")
            elseif mode=="activity" then
                assert(result.count==1 and result.rows[1].state=="working")
            end
            return result.problem or result.clientID,selected,focused
        end
        for _,test in ipairs({
            {"ok","reviewed",1,1},{"discover","reviewed",0,0},{"activity","reviewed",0,0},
            {"ambiguous","client",0,0},{"disconnected","client",0,0},{"detached","client",0,0},
            {"refreshed","client",0,0},{"local","client",0,0},{"wrongHost","client",0,0},
            {"wrongPin","client",0,0},{"replaced","missing",0,0},{"declined","refused",1,0},
            {"lost","verify",1,0},{"moved","verify",1,0},{"reconnected","verify",1,0},
            {"wrongAck","verify",1,0},{"stolen","verify",1,1},
            {"alreadySelected","reviewed",1,0},{"movedAtWrite","verify",1,1}
        }) do
            local result,selected,focused=scenario(test[1])
            assert(result==test[2] and selected==test[3] and focused==test[4],test[1])
        end
        print("passed")
        """#
        let output = try await RexProcess(executable: URL(fileURLWithPath: executable)).run(arguments: ["-e", script])
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "passed\n")
    }
}
