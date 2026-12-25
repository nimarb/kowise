local State=require("kowise/file_state")
-- List actions share one bounded, ordered preview. No action targets
-- invisible pages just because a filter happens to match them.
local Options=require("kowise/options")
local Actions={}
local function row(title,sub,tap)
    return {title=title,sub=sub,tap=tap}
end
local function ids(list)
    local result={}
    for _,d in ipairs(list) do result[#result+1]=d.id end
    return result
end
local function amount(bytes)
    if bytes>=1073741824 then return ("%.1f GiB"):format(bytes/1073741824) end
    if bytes>=1048576 then return ("%.1f MiB"):format(bytes/1048576) end
    return math.ceil(bytes/1024).." KiB"
end

function Actions.isPicked(w,id)
    for i,d in ipairs(w.picks) do if d.id==id then return i end end
end
function Actions.pick(w,d)
    local i=Actions.isPicked(w,d.id)
    if i then table.remove(w.picks,i)
    elseif #w.picks>=100 then w.host:notice("Review these 100 articles first.") return
    else w.picks[#w.picks+1]={id=d.id,title=d.title} end
    w:rebuild()
end
function Actions.pickPage(w,items)
    local added=0
    for _,d in ipairs(items) do
        if #w.picks>=100 then break end
        if not Actions.isPicked(w,d.id) then
            w.picks[#w.picks+1]={id=d.id,title=d.title}
            added=added+1
        end
    end
    if added==0 then w.host:notice("No more articles to select on this page.") end
    w:rebuild()
end
function Actions.reviewSelection(w)
    if #w.picks==0 then w.host:notice("Tap an article to select it first.") return end
    w:push("reviewPicks",w.picks)
end

function Actions.actions(w)
    local c=w.catalog
    local batch=(w.host.transfer or c:state("paused_job")) and {} or c:batchState()
    local cap=c.config.library.preview_limit
    local n=c.config.downloads.per_sync
    n=math.min(100,Options.downloadLimit(c.config,n==0 and 10 or n))
    local rows={
        row("Download next "..n,"First eligible articles in this sort order",function()
            local plan=c:forDownload(w.view,n)
            if #plan==0 then w.host:notice("No new articles in this view to download.") return end
            w:push("plan",plan)
        end),
        row("Select articles","Download, tag or archive across pages",function()
            w.picks={}
            w:home()
        end),
    }
    local function step(direction)
        if c:stepBatch(direction) then
            w.view.page,w.view.anchor=1,nil
            w:home()
        elseif direction==1 then w.host:start(w,"load_next") end
    end
    if batch.more then
        rows[#rows+1]=row("Load next "..cap,batch.cached and "Already on device" or "Metadata only · keep previous batch",
            function()step(1)end)
    end
    if batch.previous then
        rows[#rows+1]=row("Previous batch","Return without connecting",function()step(-1)end)
    end
    rows[#rows+1]=row("Storage","Review downloads on this Kindle",function()w:push("storage")end)
    rows[#rows+1]=row("Settings","Limits, offline and display",function()w:push("settings")end)
    return "List actions",rows
end

function Actions.plan(w,list)
    local rows={}
    local function queue(now)
        local queued=w.files:enqueue(ids(list))
        w.picks=nil
        w:home()
        if now and #queued>0 then w.host:start(w,"download",queued)
        else w.host:notice(#queued.." queued · "..(#list-#queued).." skipped") end
    end
    if w:canDownloadNow() then
        rows[#rows+1]=row("Download now","Only these "..#list.." · sync limits apply",function()queue(true)end)
    end
    rows[#rows+1]=row("Queue for sync","Preserve this order, even after sorting again",function()queue(false)end)
    for i,d in ipairs(list) do
        rows[#rows+1]=row(i..". "..d.title,"Article "..d.id,function()w:push("detail",d.id)end)
    end
    return #list.." to download",rows
end

function Actions.reviewPicks(w,list)
    local function commit(field,value,message)
        w.host:confirm(message.." for "..#list.." selected articles? Changes stay local until you sync with edits enabled.",function()
            local count,skipped=w.catalog:editMany(ids(list),field,value)
            w.picks=nil
            w:home()
            if #skipped>0 then
                w:text(count.." changed · "..#skipped.." skipped",table.concat(skipped,"\n"))
            else w.host:notice(count.." articles updated. Tap Undo to reverse.") end
        end)
    end
    local rows={
        row("Download selected","Preview eligible articles in tap order",function()
            local eligible={}
            for _,r in ipairs(list) do
                local d=w.catalog:detail(r.id)
                if State.canQueue(d) then eligible[#eligible+1]=r end
            end
            if #eligible==0 then w.host:notice("No eligible articles need a download.") return end
            w:push("plan",eligible)
        end),
        row("Add tag","Search or create a tag · keep existing tags",function()
            w:push("tags",{title="Add tag",choose=function(tag)commit("tags",tag,"Add #"..tag)end})
        end),
        row("Archive selected","Keep local copies",function()commit("location","archive","Set Archive")end),
        row("Keep selecting","Continue across pages",function()w:onBack()end),
    }
    for i,d in ipairs(list) do
        rows[#rows+1]=row(d.title,"Tap to deselect · "..d.id,function()
            table.remove(list,i)
            if #list==0 then w:onBack() else w:rebuild() end
        end)
    end
    return #list.." selected",rows
end

function Actions.storage(w)
    local s=w.files:storage()
    local free=w.files.free()
    local rows={
        row(s.copies.." copies · "..amount(s.bytes),amount(s.archived).." in Archive",
            function()w:setView({location="all",preset="downloads"})end),
        row("Review downloads",s.candidates.." candidates · unopened copies only",function()
            w:push("cleanup",{})
        end),
        row(free and amount(free).." free" or "Storage unavailable","256 MiB reserved · no automatic removal",function()
            w:text("Local storage","Only unopened, unchanged Kowise downloads without pins, trips, sidecars, annotations or pending edits can be removed. Totals cover reading copies. Removing a copy preserves its library entry and never changes Reader. Tap Restore on device to download it again.")
        end),
    }
    for _,key in ipairs({"storage_mb","article_mb","images_mb","original_mb"}) do
        local rule=Options.limits[key]
        local value=w.catalog.config.downloads[key]
        local label=key=="storage_mb" and value==0 and "Unlimited" or value.." MiB"
        rows[#rows+1]=row(rule.title,label.." · "..rule.hint,function()
            local range=rule.min.."–"..rule.max.." MiB"
            w:input(rule.title.." · "..range,tostring(value),function(answer)
                local number=answer:match("^%s*(%d+[.,]?%d?)%s*$")
                local n=number and tonumber((number:gsub(",",".")))
                if not Options.validLimit(key,n) then
                    w.host:notice("Enter "..range.." with up to one decimal place.")
                    return
                end
                if w.host.transfer then w.host:pauseTransfer() end
                w.catalog.config:set("downloads",key,n)
                w:rebuild()
            end,"number")
        end)
    end
    rows[#rows+1]=row("Budget usage",amount(w.files:usage()).." · copies and covers",function()
        w:text("Storage budget","Notes, search data and exports are separate. A full budget pauses downloads. Review local copies to free space.")
    end)
    return "Storage",rows
end

function Actions.cleanup(w,picks)
    local rows={}
    local list,page,pages=w.files:cleanupPage(w.sheet_page,math.max(1,w.capacity-1))
    rows[1]=row("Remove "..#picks.." downloads","Select up to 20 · confirm before removal",function()
        if #picks==0 then w.host:notice("Select a local copy first.") return end
        Actions.confirmRemoval(w,picks)
    end)
    for _,d in ipairs(list) do
        local selected
        for i,pick in ipairs(picks) do if pick.id==d.id then selected=i end end
        rows[#rows+1]=row((selected and "☑ " or "☐ ")..d.title,amount(d.bytes).." · "..d.id,function()
            if selected then table.remove(picks,selected)
            elseif #picks<20 then picks[#picks+1]=d
            else w.host:notice("Review these 20 downloads first.") end
            w:rebuild()
        end)
    end
    return "Local copies",rows,page,pages
end

function Actions.confirmRemoval(w,picks)
    local preview,bytes={},0
    for _,d in ipairs(picks) do
        local file=w.files:removable(d.id)
        if not file or file.path~=d.path or d.digest and d.digest~=file.digest then
            w.host:notice(d.title.." is protected or changed. No downloads removed.")
            return
        end
        preview[#preview+1]=file
        bytes=bytes+file.bytes
    end
    w:push("removePreview",{list=preview,bytes=bytes})
end
function Actions.removePreview(w,preview)
    local rows={row("Confirm removal",amount(preview.bytes).." · local files only",function()
        w.host:confirm("Remove "..#preview.list.." local copies ("..amount(preview.bytes)..")? Reader and library entries stay unchanged. Restore manually to download again.",function()
            local count=0
            for _,d in ipairs(preview.list) do
                if w.files:removeCopy(d) then count=count+1 end
            end
            w:home()
            w.host:notice(count.." removed · "..(#preview.list-count).." skipped")
        end)
    end)}
    for _,d in ipairs(preview.list) do
        rows[#rows+1]=row(d.title,amount(d.bytes).." · "..d.id,function()w:text(d.title,d.id.."\n"..d.path)end)
    end
    return #preview.list.." local copies",rows
end

return Actions
