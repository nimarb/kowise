local State=require("kowise/file_state")
-- List actions share one bounded, ordered preview. No action targets
-- invisible pages just because a filter happens to match them.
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
    local batch=w:batchState()
    local cap=c.config.library.preview_limit
    local n=10
    local rows={
        row("Settings","Account, library, downloads and sync",function()w:push("settings")end),
        row("Download next "..n,"First eligible articles in this sort order",function()
            local plan=c:forDownload(w.view,n)
            if #plan==0 then w.host:notice("No new articles in this view to download.") return end
            w:push("plan",plan)
        end),
        row("Select articles","Download, tag or archive across pages",function()
            w.picks={}
            w:push("library")
        end),
    }
    if batch.more then
        rows[#rows+1]=row("Load next "..cap,batch.cached and "Already on device" or "Load metadata only and keep the previous batch",
            function()w:stepBatch(1)end)
    end
    if batch.previous then
        rows[#rows+1]=row("Previous batch","Return without connecting",function()w:stepBatch(-1)end)
    end
    local title=batch.number and batch.number>1 and ("Menu (Batch "..batch.number..")") or "Menu"
    return title,rows
end

function Actions.plan(w,list)
    local rows={}
    local function queue(now)
        local queued=w.files:enqueue(ids(list))
        w:home()
        if now and #queued>0 then w.host:start(w,"download",queued)
        else w.host:notice(#queued.." queued, "..(#list-#queued).." skipped") end
    end
    if w:canDownloadNow() then
        rows[#rows+1]=row("Download now","Only these "..#list,function()queue(true)end)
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
            w:home()
            if #skipped>0 then
                w:text(count.." changed, "..#skipped.." skipped",table.concat(skipped,"\n"))
            else w.host:notice(count.." articles updated. Tap Menu → Undo to reverse.") end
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
        row("Add tag","Search or create a tag. Existing tags stay",function()
            w:push("tags",{title="Add tag",choose=function(tag)commit("tags",tag,"Add #"..tag)end})
        end),
        row("Archive selected","Archived download limits apply",function()commit("location","archive","Set Archive")end),
        row("Keep selecting","Continue across pages",function()w:onBack()end),
    }
    for i,d in ipairs(list) do
        rows[#rows+1]=row(d.title,"Tap to deselect ("..d.id..")",function()
            table.remove(list,i)
            if #list==0 then w:onBack() else w:rebuild() end
        end)
    end
    return #list.." selected",rows
end

function Actions.confirmRemoval(w,d)
    local file=w.files:removable(d.id)
    if not file or file.path~=d.path then
        w.host:notice(d.title.." is protected or changed. No download removed.")
        return
    end
    w.host:confirm("Remove the local copy of “"..d.title.."” ("..amount(file.bytes)..")? The article stays in Reader.",function()
        if not w.files:removeCopy(file) then
            w.host:notice("Could not remove this copy.")
            return
        end
        w:rebuild()
    end)
end

return Actions
