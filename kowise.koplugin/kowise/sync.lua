local Position=require("kowise/position")
local Runner=require("kowise/runner")
local Sources=require("kowise/sources")
local json=require("dkjson")
local Sync={}
Sync.__index=Sync

local offline={verify=true,index=true,export=true}
local normal={"preview","changes","files","tags"}
local routes={
    sync=normal, refresh=normal, source={"preview"}, load_next={"preview"},
    download={"files"}, prepare={"files","verify"}, verify={"verify"},
    index={"index"}, export={"export"},
}
Sync.names={sync="Sync",refresh="Recheck library",load_next="Load next batch",source="Load previews",
    download="Download",prepare="Resume article download",verify="Verify downloads",
    index="Index article text",export="Export notes"}
local steps={
    preview=require("kowise/sync/previews"),
    changes=require("kowise/sync/uploads"),
    files=require("kowise/sync/downloads"),
    tags=require("kowise/sync/tags"),
}

-- Only the plan survives restart. Permission to upload must still be enabled
-- when resuming. Never persist credentials, clients or UI objects.
function Sync.plan(host,kind,ids,view)
    local c=host.catalog
    local config=c.config
    if kind=="download" then assert(#ids>0 and #ids<=100) end
    local plan={kind=kind,phase=routes[kind][1],ids=ids,scope=config.downloads.selection,
        cap=config.library.preview_limit,source=config.source}
    if routes[kind]==normal then
        plan.send,plan.progress=config.sync.local_changes,config.sync.reading_position
    elseif kind=="prepare" then
        local counts=host.files:counts(plan.scope)
        if counts.eligible+counts.retryable==0 then plan.phase="verify" end
    elseif plan.phase=="preview" then
        plan.section=Sources.section(view and view.location)
        if kind=="load_next" then plan.target=(c:batchState(plan.section).number or 0)+1 end
    end
    return plan
end

function Sync.new(host,plan,request)
    local c=host.catalog
    plan.ready,plan.failed,plan.sent=plan.ready or 0,plan.failed or 0,plan.sent or 0
    return setmetatable({c=c,plan=plan,request=request,files=host.files,
        current=Position.supported(host.managed) and host.managed.id or nil,
        previewOnly=plan.kind=="source" or plan.kind=="load_next",
        send=plan.send and c.config.sync.local_changes,
        progress=plan.progress and c.config.sync.reading_position},Sync)
end

function Sync.online(plan)
    return plan.phase~="verify" and not offline[plan.kind]
end

function Sync.compatible(c,plan)
    if offline[plan.kind] then return true end
    return plan.cap==c.config.library.preview_limit and plan.source==c.config.source
        and plan.scope==c.config.downloads.selection
end

function Sync.discard(c)
    local plan=c:state("paused_job")
    if not plan then return end
    c.db:transaction(function()
        if plan.phase=="preview" then c:discardScan(plan.section or "library") end
        c:saveState("paused_job",nil)
    end)
end

function Sync:checkpoint()
    self.c:saveState("paused_job",self.plan)
end

-- Retry the interrupted step. Each step decides how to reconcile its own
-- outstanding writes before issuing any new requests.
function Sync:failure(message,response)
    local r=response or {}
    return {status=Runner.interruption(r) or "failed",message=r.reason or message,code=r.code,oversize=r.oversize}
end

function Sync:page(q,field)
    local r=self.request(q)
    local rows=type(r.data)=="table" and r.data.results
    local mt=type(rows)=="table" and getmetatable(rows)
    if r.code~=200 or type(rows)~="table" or rows==json.null or mt and mt.__jsontype=="object" then
        return nil,self:failure("Invalid Reader response",r)
    end
    field=field or "id"
    for _,row in ipairs(rows) do
        if type(row)~="table" or type(row[field])~="string" or row[field]=="" then
            return nil,self:failure("Invalid Reader response")
        end
    end
    return rows,r
end

function steps.verify(sync)
    local files,plan=sync.files,sync.plan
    local scope=plan.kind=="prepare" and plan.scope or nil
    if scope then
        local stop=files:trim(sync.process)
        if stop then return stop end
    end
    local total=scope and files:counts(scope).ready or files:copyCount()
    local failed,stop,checked=files:verify(plan,function(rows,n)
        return Runner.task(sync.job,sync.active,{op="local",label="Verifying downloads: "..n.." checked",
            completed=n,total=total},function()return files.checkBatch(rows,files.checks)end)
    end,scope,function()sync:checkpoint()end)
    if stop then return stop end
    if scope then
        local stats=files:counts(scope)
        sync.message=("%d checked, %d still needed"):format(checked,stats.total-stats.ready)
    else sync.message=("%d checked, %d need attention"):format(checked,failed) end
end

function steps.index(sync)
    local c=sync.c
    c:ensureIndex()
    if not c.config.library.index_article_text then c.config:set("library","index_article_text",true) end
    local after,counts=nil,c:indexStatus()
    local function process(_,fn)
        return sync.process(("Indexing %d of %d"):format(counts.done,counts.total),fn)
    end
    repeat
        local n
        n,after=sync.files:indexPending(8,after,process)
        counts.done=counts.done+n
    until not sync.active() or not after
    counts=c:indexStatus()
    sync.message=("Indexed %d of %d articles"):format(counts.done,counts.total)
end

function steps.export(sync)
    local result=require("kowise/export").write(sync.c,sync.files.root,function(n)
        sync.job:report({op="export",label="Exporting "..n.." articles"})
        return Runner.yield(sync.job,sync.active)
    end)
    if result.error then return sync:failure(result.error) end
    sync.message,sync.path=result.message,result.path
end

function Sync:summary()
    if self.message then return "done",self.message end
    if self.previewOnly then return "done","Previews loaded" end
    local p=self.plan
    local text=("%d saved, %d failed, %d confirmed"):format(p.ready,p.failed,p.sent)
    if routes[p.kind]==normal then
        local pending=self.c:status()
        if pending.pending>0 then
            local status=pending.review>0 and "needs_review" or "incomplete"
            return status,text..(", %d waiting, %d for review"):format(pending.waiting,pending.review)
        end
    end
    if p.failed>0 then return "incomplete",text end
    return "done","Sync complete: "..text
end

function Sync:finish(stop)
    local c,plan=self.c,self.plan
    local status,message
    if stop then status,message=stop.status,stop.message else status,message=self:summary() end
    local resumable=stop~=nil and status~="failed"
    c.db:transaction(function()
        if resumable then self:checkpoint() else c:saveState("paused_job",nil) end
        local record={time=os.time(),kind=plan.kind,message=message,status=status}
        c:saveState("last_transfer",record)
        if status=="done" and routes[plan.kind]==normal then c:saveState("last_success",record) end
        if not stop and self.path then c:saveState("last_export",self.path) end
    end)
    return {status=status,text=message,complete=not stop,resumable=resumable,
        budgetReached=status=="budget",ready=plan.ready}
end

-- A persisted phase always names the next unfinished step.
function Sync:advance(route)
    local plan=self.plan
    for i,phase in ipairs(route) do
        if plan.phase==phase then
            self:checkpoint()
            local stop=steps[phase](self)
            if self.job and self.job.cancelled then
                return {status="paused",message="Paused. Tap Resume to continue"}
            end
            if stop then return stop end
            plan.phase=route[i+1]
        end
    end
    assert(not plan.phase,"Unknown sync step")
end

function Sync:run(job,active,token)
    self.job,self.active=job,active
    self.request=Runner.new(self.c,Runner.worker(token,active,job))
    self.process=function(text,fn)
        local data=Runner.task(job,active,{op="render",label=text},function()
            return fn(require("kowise/transport").fetch)
        end)
        if active() and not data then error("Worker stopped") end
        return data
    end
    return self:finish(self:advance(routes[self.plan.kind]))
end

return Sync
