local UI=require("ui/uimanager")
local Trapper=require("ui/trapper")
local Transport=require("kowise/transport")

local function restart()
    UI:askForRestart("KOWise update ready. Restart KOReader to use it?")
end

local function blocked(host)
    if host.transfer then return "Pause the current transfer before checking for updates." end
    local config=host:settings()
    if config.invalid then return config.invalid end
    if config.sync.airplane_mode then return "Turn off KOWise Airplane mode to check for updates." end
end

return function(host,updates)
    if updates.error then return host:notice(updates.error) end
    if updates.pending and not host.transfer then return restart() end
    local reason=blocked(host)
    if reason then return host:notice(reason) end

    -- Suspend, closing the file manager, or another request invalidates this tap.
    local ticket={}
    host.requested=ticket
    local function active()
        return host.requested==ticket and not blocked(host)
    end
    require("ui/network/manager"):runWhenConnected(function()
        if not active() then return end
        Trapper:wrap(function()
            local done,raw,status=Trapper:dismissableRunInSubprocess(function()
                return Transport.update(updates.limit)
            end,"Checking GitHub for KOWise updates…")
            if not done or not active() then return end
            if status==404 then return host:notice("No signed update file is available on GitHub.") end
            if not raw then return host:notice("Could not check GitHub. Check Wi-Fi and the device clock.") end
            local ok,version,err=pcall(updates.offer,updates,raw)
            if not ok then return host:notice("Could not verify the KOWise update.") end
            if not version then return host:notice(err) end
            UI:show(require("ui/widget/confirmbox"):new{
                text=("Install signed KOWise v%s (%d KiB)?\nInstalled version: %s"):format(
                    version,math.ceil(#raw/1024),updates.version),
                ok_text="Install",
                ok_callback=function()
                    if not active() then return end
                    host.requested=nil
                    if not pcall(updates.stage,updates,raw) then
                        return host:notice(updates.error or "Update not installed. Check available storage.")
                    end
                    restart()
                end,
            })
        end)
    end)
end
