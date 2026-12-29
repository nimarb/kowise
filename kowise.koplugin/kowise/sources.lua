-- A stable key identifies the set of locations across sync checkpoints.
-- The whole library uses Reader's unfiltered stream, with Feed skipped locally.
-- Feed always has its own filtered stream.
local Sources={library={"new","later","archive","shortlist"},
    order={"new","later","archive","shortlist","feed"}}

Sources.all=table.concat(Sources.order,",")

function Sources.selected(key)
    local selected={}
    if not key then
        for _,name in ipairs(Sources.library) do selected[name]=true end
    elseif type(key)=="string" then
        for name in key:gmatch("[^,]+") do selected[name]=true end
    end
    return selected
end

function Sources.list(selected)
    local names={}
    for _,name in ipairs(Sources.order) do
        if selected[name] then names[#names+1]=name=="new" and "inbox" or name end
    end
    return names
end

local function sourceKey(selected)
    local ordered={}
    for _,name in ipairs(Sources.order) do
        if selected[name] then ordered[#ordered+1]=name end
    end
    if #ordered==0 then return "new" end
    if selected.feed or #ordered<#Sources.library then return table.concat(ordered,",") end
end

function Sources.fromList(names)
    if names==nil then return Sources.all end
    local selected={}
    if type(names)=="table" then
        for _,name in ipairs(names) do selected[name=="inbox" and "new" or name]=true end
    end
    return sourceKey(selected)
end

function Sources.section(location)
    return location=="feed" and "feed" or "library"
end

-- Each section gets the full preview limit. Library locations share it.
-- nil selects the unfiltered library stream, false disables a section.
function Sources.forSection(key,section)
    local selected=Sources.selected(key)
    if section=="feed" then return selected.feed and "feed" or false end
    if key=="feed" then return false end
    selected.feed=nil
    return sourceKey(selected)
end

function Sources.streams(key)
    if not key then return {{}} end
    local streams={}
    for name in key:gmatch("[^,]+") do streams[#streams+1]={location=name} end
    return streams
end

-- Round robin keeps tiny batches fair. Exhausted locations give their
-- unused slots to the remaining ones. Each page uses just one API filter.
function Sources.nextPage(scan)
    local active=0
    for _,stream in ipairs(scan.streams) do
        if not stream.done then active=active+1 end
    end
    if active==0 then return end
    local turn=scan.turn or 1
    while scan.streams[turn].done do turn=turn%#scan.streams+1 end
    -- Divide by locations still owed a turn this round. Recomputing a
    -- fraction of the remaining budget for every request starves later ones.
    local left=scan.round or active
    local quota=math.min(100,math.ceil((scan.cap-scan.count)/left))
    return scan.streams[turn],quota,turn%#scan.streams+1,left>1 and left-1 or nil
end

return Sources
