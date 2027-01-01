extension RexScript {
    // attach_all with session scope lets this short-lived connection query
    // session metadata without joining any session or receiving block events.
    // No session names or pane text cross the CLI boundary.
    static let activity = [peer, statusHelpers, poll].joined(separator: "\n")
    static let poll = #"""
    local host = assert(rex.call("server.status",{})).host_id
    local sessions = {}
    for _,pin in ipairs(request.targets) do
        if pin.hostID ~= host then return failure("missing") end
        local group = sessions[pin.sessionID] or {}
        group[pin.blockID] = pin
        sessions[pin.sessionID] = group
    end
    if not request.clientID or (not request.remote and not rex.call("session.attach_all",{event_scope="session"})) then
        return failure("unsupported")
    end
    local rows = {}
    for session,pins in pairs(sessions) do
        local args = {session_id=session}
        local list = (not request.remote or attached[session]) and rex.call("session.list_blocks",args)
        local view = list and rex.call("session.view",args)
        if view then
            for _,block in ipairs(list.blocks or {}) do
                local pin = pins[block.block_id]
                if pin and block.window_id == pin.windowID then
                    local window = windowFor(view,pin.windowID)
                    if window then
                        local program,state = agent(session,block)
                        if program == pin.program then
                            rows[#rows+1] = {target=pin,state=state,focused=current(view,window,pin.blockID)}
                        end
                    end
                end
            end
        end
    end
    if selectedClient() ~= client then return failure("client") end
    if request.remote then
        for _,row in ipairs(rows) do
            if not attached[row.target.sessionID] then return failure("client") end
        end
    end
    return {clientID=client,count=#rows,rows=#rows>0 and rows or nil}
    """#
}
