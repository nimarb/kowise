-- A sync outlives individual FileManager, ReaderUI and library widgets.
-- Only the current presenter may redraw or pause it. SQLite work stays on
-- KOReader's event loop, with at most one network subprocess outstanding.
local UI=require("ui/uimanager")
local Operations=require("kowise/operations")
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
    if q.op~="image" and q.op~="raw" and q.op~="render" then self.item=q.op=="body" and q.id or nil end
    if q.completed then
        self.completed,self.total=q.completed,q.total
    elseif q.op~="image" and q.op~="raw" and q.op~="render" then
        self.completed,self.total=nil,nil
    end
    if q.op=="body" and self.total and self.total>0 then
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

local function finish(job,ok,result)
    if current~=job then return end
    current=nil
    job.signal=nil
    local host=job.host
    if host then host.transfer=nil end
    local message
    if job.cancelled then message=job.pauseMessage or "Paused. Tap Resume to continue"
    elseif not ok then message="Sync stopped. Check storage and retry"
    elseif result.error or result.partial then message=result.error or result.partial
    elseif result.message then message=result.message
    elseif job.batch then message="Previews loaded"
    else
        message=("%d saved, %d failed, %d confirmed"):format(result.ready,result.failed,result.sent)
    end
    local complete=ok and not job.cancelled and not result.error and not result.partial
    local resumable=job.plan and (job.cancelled or ok and (result.partial or result.error=="Storage budget reached"
        or result.error=="Storage unavailable or low" or result.error=="Paused"))
    if job.plan then
        local saved=pcall(function()
            local c=job.catalog
            if not resumable then c:saveState("paused_job",nil) end
            local normal=job.plan.kind=="sync" or job.plan.kind=="refresh"
            local success=false
            if normal and complete then
                local status=c:status()
                success=result.failed==0 and status.pending==0
                if status.pending>0 then
                    message=message..(", %d waiting, %d for review"):format(status.waiting,status.review)
                elseif not result.message then
                    message="Sync complete: "..message
                end
            end
            local record={time=os.time(),kind=job.plan.kind,message=message}
            c:saveState("last_transfer",record)
            if success then c:saveState("last_success",record) end
            if complete and result.path then c:saveState("last_export",result.path) end
        end)
        if not saved then
            message="Could not save transfer status. Check storage"
            complete=false
        end
    end
    if not host or host.catalog~=job.catalog then job.catalog:close() end
    if not host then return end
    local summary={text=message,finished=true,complete=complete,resumable=resumable and true or false,
        budgetReached=message=="Storage budget reached"}
    if not complete then summary.completed,summary.total=job.completed,job.total end
    host.transferResult=summary
    local browser=host.browser
    if complete then
        if job.batch and browser and browser==job.origin and browser.view==job.batchView and browser.mode==job.batchMode
            and job.plan.section==Sources.section(browser.view.location) then
            browser.view.page,browser.view.anchor=1,nil
            browser:home()
        elseif job.initialPosition and host==job.reader and host.managed
            and require("kowise/position").current(host.ui)==job.initialPosition then
            host:resumePosition()
        end
    end
    host:updateTransfer(true)
    if job.notify and not job.cancelled then host:notice(message,complete and 2 or nil) end
    if resumable then return end
    UI:scheduleIn(5,function()
        if host.transferResult==summary then
            host.transferResult=nil
            host:updateTransfer(true)
        end
    end)
    if complete and result.ready==1 and job.onDownloaded and browser and browser==job.origin then
        browser:invoke(job.onDownloaded)
    end
end

function Transfer.run(host,work,batch,syncPosition,plan)
    if current then return end
    local job=setmetatable({host=host,profile=host:profile(),catalog=host.catalog,
        batch=batch,plan=plan,text=plan and Operations.names[plan.kind] or "Starting sync"},Transfer)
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
            if plan then job.catalog:saveState("paused_job",plan) end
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
            job.pauseMessage="Link save interrupted. Check Readwise"
            local Runner=require("kowise/runner")
            local request=Runner.new(job.catalog,Runner.worker(token,active,job))
            local r=request({op="save_link",body={url=url},label="Adding to Readwise"})
            if (r.code==201 or r.code==200) and r.data and type(r.data.id)=="string" and r.data.id~="" then
                return {message=r.code==201 and "Added to Readwise" or "Already in Readwise"}
            end
            return {error=r.reason or "Could not confirm the save. Check Readwise."}
        end)
    end)
end

function Transfer.startOperation(host,browser,kind,ids,onDownloaded)
    if current or browser and browser.closed then return end
    local c=host.catalog
    local paused=c:state("paused_job")
    local resuming=kind=="resume"
    if paused and not resuming then
        host:notice("Resume or discard the paused task in Sync details first.")
        return
    end
    if resuming and not paused then return end
    local plan=paused or Operations.new(c,kind,ids,browser and browser.view)
    if not Operations.compatible(c,plan) then
        host:notice("Limits or selection changed. Discard the paused task in Sync details to start again.")
        return
    end
    if plan.kind=="prepare" and not resuming then
        local counts=host.files:counts(plan.scope)
        if counts.eligible+counts.retryable==0 then plan.phase="verify" end
    end
    whenReady(host,browser,Operations.online(plan),function(token)
        if not Operations.compatible(c,plan) then return end
        if host.managed then host.ui:saveSettings() end
        local options=Operations.options(host,plan,resuming)
        Transfer.run(host,function(job,active)
            -- Opening belongs to this tap, never to a resumed download.
            if onDownloaded then job.origin,job.onDownloaded=browser,onDownloaded end
            return Operations.execute(job,active,options,token)
        end,options.metadata_only,options.progress,plan)
    end)
end

return Transfer
