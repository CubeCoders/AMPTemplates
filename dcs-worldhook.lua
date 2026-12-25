-- Installed by AMP. Writes mission and player events to dcs.log so AMP can show the server state and player list.
local ampHook = {}
local players = {}

function ampHook.onMissionLoadEnd()
    log.write('AMP', log.INFO, 'Mission loaded: ' .. tostring(DCS.getMissionName()))
end

function ampHook.onPlayerConnect(id)
    if id == net.get_server_id() then return end
    local name = net.get_player_info(id, 'name')
    if name then
        players[id] = name
        log.write('AMP', log.INFO, 'Player connected: ' .. name)
    end
end

function ampHook.onPlayerDisconnect(id, err_code)
    local name = players[id]
    if name then
        players[id] = nil
        log.write('AMP', log.INFO, 'Player disconnected: ' .. name)
    end
end

DCS.setUserCallbacks(ampHook)
log.write('AMP', log.INFO, 'AMP hook loaded')
