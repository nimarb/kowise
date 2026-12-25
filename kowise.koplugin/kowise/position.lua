-- Reader exchanges fractions. KOReader keeps the exact xpointer and
-- converts the fraction only after laying out this edition of the document.
local Position={}

function Position.valid(value)
    return type(value)=="number" and value>=0 and value<=1
end

function Position.supported(file)
    return file and (file.kind=="html" or file.kind=="epub")
end

function Position.current(ui)
    -- Use the document position even if a custom footer shows chapter progress.
    if ui.rolling and ui.rolling.getLastPercent then
        local ok,value=pcall(ui.rolling.getLastPercent,ui.rolling)
        if ok and Position.valid(value) then return value end
    end
    local footer=ui.view and ui.view.footer
    local value=footer and footer.percent_finished
    if Position.valid(value) then return value end
end

function Position.restore(ui,target)
    if not Position.valid(target) or target==0 or not ui.rolling or not ui.handleEvent then return end
    local settings=ui.doc_settings
    -- Don't force the same jump every time the reader revisits an earlier page.
    if settings and settings:readSetting("kowise_position")==target then return end
    local here=Position.current(ui)
    if not here then return end
    local moved=false
    if target>here+0.000001 then
        local Event=require("ui/event")
        local event
        if ui.view and ui.view.view_mode=="page" then
            local pages=ui.document:getPageCount()
            if not pages or pages<1 then return end
            -- getLastPercent returns current_page / page_count in page mode.
            local page=math.max(1,math.ceil(target*pages-0.000001))
            event=Event:new("GotoPage",page)
        else
            event=Event:new("GotoPercent",target*100)
        end
        if not ui:handleEvent(event) then return end
        moved=true
    end
    if settings and settings.saveSetting then settings:saveSetting("kowise_position",target) end
    return moved
end

return Position
