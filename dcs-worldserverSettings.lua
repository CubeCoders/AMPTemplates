-- Written by AMP on every start from the instance settings. Change the settings in AMP:
-- edits made here or in the DCS Web GUI are replaced the next time the server starts.
local missions = {}
for line in ([==[{{missionList}}]==]):gmatch("[^\r\n]+") do
    line = line:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" then
        if not line:find(":", 1, true) then
            line = "S:\\Missions\\" .. line
        end
        missions[#missions + 1] = line
    end
end

cfg =
{
    ["name"] = [==[{{name}}]==],
    ["description"] = [==[{{description}}]==],
    ["password"] = [==[{{password}}]==],
    ["port"] = {{port}},
    ["maxPlayers"] = {{maxPlayers}},
    ["isPublic"] = {{isPublic}},
    ["require_pure_clients"] = {{require_pure_clients}},
    ["require_pure_models"] = {{require_pure_models}},
    ["require_pure_textures"] = {{require_pure_textures}},
    ["require_pure_scripts"] = {{require_pure_scripts}},
    ["missionList"] = missions,
    ["listStartIndex"] = {{listStartIndex}},
    ["listShuffle"] = {{listShuffle}},
    ["listLoop"] = {{listLoop}},
    ["advanced"] =
    {
        ["resume_mode"] = {{resume_mode}},
        ["sav_autosave"] = {{sav_autosave}},
        ["maxPing"] = {{maxPing}},
        ["client_inbound_limit"] = {{client_inbound_limit}},
        ["client_outbound_limit"] = {{client_outbound_limit}},
        ["allow_object_export"] = {{allow_object_export}},
        ["allow_sensor_export"] = {{allow_sensor_export}},
        ["allow_ownship_export"] = {{allow_ownship_export}},
        ["allow_trial_only_clients"] = {{allow_trial_only_clients}},
        ["allow_change_skin"] = {{allow_change_skin}},
        ["allow_change_tailno"] = {{allow_change_tailno}},
        ["server_can_screenshot"] = {{server_can_screenshot}},
        ["voice_chat_server"] = {{voice_chat_server}},
        ["allow_dynamic_radio"] = {{allow_dynamic_radio}},
        ["allow_players_pool"] = {{allow_players_pool}},
        ["disable_events"] = {{disable_events}},
        ["event_Connect"] = {{event_Connect}},
        ["event_Kill"] = {{event_Kill}},
        ["event_Takeoff"] = {{event_Takeoff}},
        ["event_Crash"] = {{event_Crash}},
        ["event_Ejecting"] = {{event_Ejecting}},
        ["event_Role"] = {{event_Role}},
        ["enable_coalition_join_cooldown"] = {{enable_coalition_join_cooldown}},
        ["coalition_join_cooldown_seconds"] = {{coalition_join_cooldown_seconds}},
        ["coalition_join_cooldown_save"] = {{coalition_join_cooldown_save}},
    },
}
