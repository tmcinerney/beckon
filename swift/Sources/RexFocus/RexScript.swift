// This is fixed application code. All user and server identifiers travel as JSON data.
// The versioned Rex CLI runs it in one short-lived connection to one Rex server.
enum RexScript {
    static let peer = #"""
    local request = rex.args
    local function failure(code, detail)
        return {problem=code, detail=detail}
    end

    -- No "first connected app" default. Match a local peer and pin its Rex client ID.
    local function selectedClient()
        local found, details
        for _,c in ipairs(assert(rex.call("client.list",{})).clients or {}) do
            local peer = c.principal or {}
            local info = c.info or {}
            if c.connection_state == "connected" and info.kind == "app" and info.name == "Rex"
                and peer.kind == "peer" and peer.transport == "unix"
                and peer.uid == request.uid and peer.pid == request.pid then
                if found then return nil end
                found, details = c.client_id, info
            end
        end
        return found, details
    end

    local client, clientInfo = selectedClient()
    if not client or (request.clientID and request.clientID ~= client) then return failure("client") end
    """#

    static let statusHelpers = #"""
    -- Only discovery uses a program title. Focus checks and polling return identity and state.
    local function agent(session, block)
        if block.creator_name ~= "com.superlogical.terminal" or block.placement ~= "placed" then return end
        local status,err = rex.call("block.method",{session_id=session,block_id=block.block_id,
                                                method="program_status",args={}})
        local records = type(status) == "table" and status.records
        if err ~= nil or type(records) ~= "table" or type(records[1]) ~= "table" then return end
        for key in pairs(records) do if key ~= 1 then return end end
        local record = records[1]
        local program = record.effective_app or record.app
        if type(program) == "string" and program ~= "" and type(record.state) == "string" then
            return program, record.state, record.title
        end
    end

    local function windowFor(view, id)
        for _,window in ipairs(view.windows or {}) do
            if window.window_id == id then return window end
        end
    end

    local function current(view, window, id)
        return view.active_window_id == window.window_id and window.focused_block_id == id
    end
    """#

    static let source = [peer, capabilities, statusHelpers, discovery, selection].joined(separator: "\n")

    static let capabilities = #"""
    local capabilities = assert(rex.call("client.inspect",{client_id=client}))
    local canSelect = false
    for _,a in ipairs(capabilities.actions or {}) do
        if a.name == "session.select" and a.kind == "client" then canSelect = true end
    end
    if not canSelect then return failure("unsupported") end

    local host = assert(rex.call("server.status",{})).host_id
    local pin = request.target
    if not host or (pin and host ~= pin.hostID) then return failure("client") end
    """#

    static let discovery = #"""
    if not pin then
        local function name(value)
            if type(value) == "string" and #value <= 320 then return value end
        end
        local function terminalTitle(session, block)
            local reply, err = rex.call("block.method",{session_id=session,block_id=block,
                                                       method="title",args={}})
            if not err and type(reply) == "table" then return name(reply.title) end
        end
        local panes = {}
        for _,s in ipairs(assert(rex.call("session.list",{})).sessions or {}) do
            local args = {session_id=s.session_id}
            if (request.remote and attached[s.session_id]) or (not request.remote and rex.call("session.attach",args)) then
                local view = assert(rex.call("session.view",args))
                for _,b in ipairs(assert(rex.call("session.list_blocks",args)).blocks or {}) do
                    local w = windowFor(view,b.window_id)
                    local program,state,programTitle = agent(s.session_id,b)
                    if w and program then
                        local target = {hostID=host,sessionID=s.session_id,windowID=b.window_id,
                                        blockID=b.block_id,program=program}
                        panes[#panes+1] = {target=target,session=name(s.label) or "",
                            window=name(w.label) or "",label=name(b.label),programTitle=name(programTitle),
                            terminalTitle=not request.remote and terminalTitle(s.session_id,b.block_id) or nil,
                            state=state,focused=current(view,w,b.block_id)}
                    end
                end
            end
        end
        if request.remote then
            if selectedClient() ~= client then return failure("client") end
            for _,pane in ipairs(panes) do
                if not attached[pane.target.sessionID] then return failure("client") end
            end
        end
        return {clientID=client,count=#panes,panes=#panes>0 and panes or nil}
    end

    """#

    static let selection = #"""
    local session = {session_id=pin.sessionID}
    local function matches()
        local list,err = rex.call("session.list_blocks",session)
        if err or type(list) ~= "table" or type(list.blocks) ~= "table" then return nil end
        local block
        for index,b in pairs(list.blocks) do
            if type(index) ~= "number" or type(b) ~= "table" or type(b.block_id) ~= "string" then return nil end
            if b.block_id == pin.blockID then
                if block then return nil end
                block = b
            end
        end
        if not block then return false end
        if type(block.placement) ~= "string" or type(block.creator_name) ~= "string" then return nil end
        if block.placement ~= "placed" or block.creator_name ~= "com.superlogical.terminal" then return false end
        if type(block.window_id) ~= "string" then return nil end
        if block.window_id ~= pin.windowID then return false end
        local program = agent(pin.sessionID,block)
        if not program then return nil end
        return program == pin.program
    end

    if not request.clientID then return failure("client") end
    if not request.remote and not rex.call("session.attach",session) then return failure("verify") end
    local match = matches()
    if match == false and (request.operation == "focus" or request.operation == "check") then
        if selectedClient(pin.sessionID) ~= client then return failure("client") end
        return {problem="missing",clientID=client}
    end
    if not match then return failure("verify") end
    local function verify()
        local view = assert(rex.call("session.view",session))
        local window = windowFor(view,pin.windowID)
        if not window or not current(view,window,pin.blockID) or selectedClient(pin.sessionID) ~= client or not matches() then
            return failure("verify")
        end
        return {clientID=client,focused=pin}
    end
    if request.operation == "verify" then return verify() end
    if request.operation ~= "focus" then return {clientID=client,checked=pin} end

    -- Never change shared pane focus if the requested GUI declines the session switch.
    if request.remote and selectedClient(pin.sessionID) ~= client then return failure("client") end
    local ack,err = rex.call("client.perform",{client_id=client,action="session.select",origin="key",
        timeout_ms=1500,args={session_id=pin.sessionID,window_id=pin.windowID}})
    if err or not ack then
        if type(err)=="table" and err.code=="timeout" then return failure("verify") end
        local reason = type(err)=="table" and err.message or tostring(err)
        return failure("refused",reason)
    end
    if ack.performed_by ~= client or selectedClient(pin.sessionID) ~= client then return failure("verify") end
    if request.remote then
        local view = rex.call("session.view",session)
        local window = view and windowFor(view,pin.windowID)
        if not window then return failure("verify") end
        if current(view,window,pin.blockID) then return verify() end
    end
    -- focus_block has no window or revision condition. Check as late as
    -- possible and read back once, even if the pane moves during the call.
    if not matches() then return failure("verify") end
    if not rex.call("session.focus_block",{session_id=pin.sessionID,block_id=pin.blockID}) then
        return failure("verify")
    end
    return verify()
    """#
}
