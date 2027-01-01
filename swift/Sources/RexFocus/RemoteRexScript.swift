extension RexScript {
    // Always run against the local server, even when checking a remote route.
    // hosts.list doesn't synchronize a roaming home or probe the saved endpoints.
    static let computers = peer + "\n" + #"""
    if not clientInfo.label then return failure("client") end
    for _,c in ipairs(assert(rex.call("client.list",{})).clients or {}) do
        local info = c.info or {}
        if c.client_id ~= client and info.kind == "app" and info.label == clientInfo.label then
            return failure("client")
        end
    end
    local server = assert(rex.call("server.status",{}))
    local socket
    for _,listener in ipairs(server.listeners or {}) do
        if listener.primary and listener.transport == "unix" then socket = listener.endpoint end
    end
    return {localHost=server.host_id,clientID=client,viewer=clientInfo,socket=socket,
            hosts=assert(rex.call("hosts.list",{})).hosts}
    """#

    static let remoteDiscovery = [remotePeer, capabilities, statusHelpers, discovery].joined(separator: "\n")
    static let remoteSelection = [remotePeer, capabilities, statusHelpers, selection].joined(separator: "\n")
    static let remoteActivity = [remotePeer, statusHelpers, poll].joined(separator: "\n")

    // A remote peer PID belongs to the transport. The local app's verified
    // label is a discovery filter only. Every operation needs the reviewed ID.
    static let remotePeer = #"""
    local request = rex.args
    local function failure(code, detail)
        return {problem=code, detail=detail}
    end
    local route = request.remote
    local server = assert(rex.call("server.status",{})).host_id
    if not route or not server or server == route.localHost or
        (route.expectedHost and route.expectedHost ~= server) then return failure("client") end

    local attached = {}
    local function selectedClient(requiredSession)
        local found
        for _,c in ipairs(assert(rex.call("client.list",{})).clients or {}) do
            local info = c.info or {}
            if info.kind == "app" and info.label == route.label then
                if found or c.connection_state ~= "connected" or info.name ~= "Rex"
                    or info.platform ~= "macos" or info.version ~= route.version
                    or type(c.client_id) ~= "string" then return nil end
                found = c.client_id
                attached = {}
                for _,id in ipairs(c.session_ids or {}) do attached[id] = true end
            end
        end
        if requiredSession and not attached[requiredSession] then return nil end
        return found
    end

    local client = selectedClient(request.target and request.target.sessionID)
    if not client or (request.clientID and request.clientID ~= client) then return failure("client") end
    if not rex.call("session.attach_all",{event_scope="session"}) then return failure("unsupported") end
    """#
}
