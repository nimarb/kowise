-- A sync outlives individual FileManager, ReaderUI and library widgets.
-- Only the current presenter may redraw or pause it. SQLite work stays on
-- KOReader's event loop, with at most one network subprocess outstanding.
local UI=require("ui/uimanager")
local Sync=require("kowise/sync")
local Sources=require("kowise/sources")
local Transfer={}
Transfer.__index=Transfer
local current

function Transfer.isOpen(path)
    local host=current and current.host
    return host and host.ui.document and host.ui.document.file==path
end

function Transfer.attach(host)
    if not current then return end
    if current.profile~=host:profile() then
        current:pause()
        return
    end
    current.host=host
    host.transfer=current
end

function Transfer.detach(host)
    if current and current.host==host then
        current.host,current.reader,current.origin=nil,nil,nil
    end
    host.transfer=nil
    host.transferResult=nil
end

function Transfer:pause()
    if current~=self or self.cancelled then return end
    self.cancelled=true
    local signal=self.signal
    self.signal=nil
    if signal and signal.dismiss_callback then signal.dismiss_callback() end
end

function Transfer:report(q,delay)
    local text=q.label or "Syncing"
    local previous=self.item
    if q.op~="image" and q.op~="raw" and q.op~="render" then
        self.item=q.op=="body" and q.id or nil
        self.completed,self.total=q.completed,q.total
    end
    if q.op=="body" and q.completed and self.total and self.total>0 then
        self.total=math.max(q.completed+1,self.total)
        text="Downloading "..(q.completed+1).." of "..self.total
    end
    self.waitUntil=delay and os.time()+delay
    if delay then
        local untilTime=self.waitUntil
        local label=text
        local function countdown()
            if current~=self or self.waitUntil~=untilTime then return end
            local left=untilTime-os.time()
            if left<=0 then return end
            self.text="Waiting "..left.." s: "..label
            if self.host then self.host:updateTransfer(false) end
            UI:scheduleIn(math.min(5,left),countdown)
        end
        text="Waiting "..delay.." s: "..text
        UI:scheduleIn(math.min(5,delay),countdown)
    end
    if self.text==text and previous==self.item then return end
    self.text=text
    if self.host then
        local w=self.host.browser
        local refresh=w and previous~=self.item and
            (w.mode=="sync" or w.mode=="downloadSettings" or w.mode=="detail" and
            (w.selected==previous or w.selected==self.item))
        if w and w.mode=="library" and previous~=self.item then
            for _,r in ipairs(w.model.rows) do
                if r.id==self.item or r.id==previous then refresh=true break end
            end
        end
        self.host:updateTransfer(refresh)
    end
end

local function finish(job,ok,summary)
    if current~=job then return end
    current=nil
    job.signal=nil
    local host=job.host
    if host then host.transfer=nil end
    if not host or host.catalog~=job.catalog then job.catalog:close() end
    if not host then return end
    if not ok then
        summary={text="Sync stopped. Check storage and retry",complete=false,resumable=job.plan~=nil}
    end
    summary.finished=true
    local complete=summary.complete
    if not complete then summary.completed,summary.total=job.completed,job.total end
    host.transferResult=summary
    local browser=host.browser
    if complete and job.batch and browser and browser==job.origin and browser.view==job.batchView
        and browser.mode==job.batchMode and job.plan.section==Sources.section(browser.view.location) then
        browser.view.page,browser.view.anchor=1,nil
        browser:home()
    elseif complete and job.initialPosition and host==job.reader and host.managed
        and require("kowise/position").current(host.ui)==job.initialPosition then
        host:resumePosition()
    end
    host:updateTransfer(true)
    if job.notify and not job.cancelled then host:notice(summary.text,complete and 2 or nil) end
    if summary.resumable then return end
    UI:scheduleIn(5,function()
        if host.transferResult==summary then
            host.transferResult=nil
            host:updateTransfer(true)
        end
    end)
    if complete and summary.ready==1 and job.onDownloaded and browser and browser==job.origin then
        browser:invoke(job.onDownloaded)
    end
end

function Transfer.run(host,work,batch,syncPosition,plan)
    if current then return end
    local job=setmetatable({host=host,profile=host:profile(),catalog=host.catalog,
        batch=batch,plan=plan,text=plan and Sync.names[plan.kind] or "Starting sync"},Transfer)
    if batch then
        job.origin=host.browser
        job.batchView=host.browser and host.browser.view
        job.batchMode=host.browser and host.browser.mode
    elseif syncPosition and host.managed then
        job.reader=host
        job.initialPosition=require("kowise/position").current(host.ui)
    end
    current=job
    host.transfer,host.transferResult=job,nil
    local function active() return current==job and not job.cancelled end
    require("ui/trapper"):wrap(function()
        local ok,result=pcall(function()
            local browser=host.browser
            if browser and browser.mode=="sync" and not host.ui.document then
                browser:home()
            else
                if browser and browser.mode=="sync" then UI:close(browser) end
                host:updateTransfer(true)
            end
            return work(job,active)
        end)
        finish(job,ok,result)
    end)
end

local function whenReady(host,browser,online,start)
    local c=host.catalog
    if online and c.config.sync.airplane_mode then host:notice("Turn off Airplane mode in Settings to use Readwise.") return end
    if online and not host:hasToken() then
        if browser then browser:push("settings") else host:show("settings") end
        return
    end
    local ticket,token={},online and host:token()
    host.requested=ticket
    local function run()
        if current or host.requested~=ticket or browser and browser.closed or c~=host.catalog
            or online and (c.config.sync.airplane_mode or token~=host:token()) then return end
        host.requested=nil
        start(token)
    end
    if online then require("ui/network/manager"):runWhenConnected(run) else run() end
end

-- A one-off save never persists the URL or replaces a paused sync plan.
function Transfer.saveLink(host,url)
    if current then host:notice("Wait for the current transfer to finish or pause it first.") return end
    whenReady(host,nil,true,function(token)
        Transfer.run(host,function(job,active)
            job.notify=true
            local Runner=require("kowise/runner")
            local request=Runner.new(job.catalog,Runner.worker(token,active,job))
            local r=request({op="save_link",body={url=url},label="Adding to Readwise"})
            if job.cancelled then return {text="Link save interrupted. Check Readwise",complete=false} end
            if (r.code==201 or r.code==200) and r.data and type(r.data.id)=="string" and r.data.id~="" then
                return {complete=true,text=r.code==201 and "Added to Readwise" or "Already in Readwise"}
            end
            return {complete=false,text=r.reason or "Could not confirm the save. Check Readwise."}
        end)
    end)
end

function Transfer.startOperation(host,browser,kind,ids,onDownloaded)
    if current or browser and browser.closed then return end
    local c=host.catalog
    local paused=c:state("paused_job")
    if paused and kind~="resume" then
        host:notice("Resume or discard the paused task in Sync details first.")
        return
    end
    if kind=="resume" and not paused then return end
    local plan=paused or Sync.plan(host,kind,ids,browser and browser.view)
    if not Sync.compatible(c,plan) then
        host:notice("Limits or selection changed. Discard the paused task in Sync details to start again.")
        return
    end
    whenReady(host,browser,Sync.online(plan),function(token)
        if not Sync.compatible(c,plan) then return end
        if host.managed then host.ui:saveSettings() end
        local sync=Sync.new(host,plan)
        Transfer.run(host,function(job,active)
            -- Opening belongs to this tap, never to a resumed download.
            if onDownloaded then job.origin,job.onDownloaded=browser,onDownloaded end
            return sync:run(job,active,token)
        end,sync.previewOnly,sync.progress,plan)
    end)
end

return Transfer
