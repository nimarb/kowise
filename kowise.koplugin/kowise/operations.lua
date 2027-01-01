-- A persisted operation contains user intent and checkpoints only. Credentials,
-- network clients, widgets and file handles are always supplied by the host.
local Sync=require("kowise/sync")
local Runner=require("kowise/runner")
local Position=require("kowise/position")
local Sources=require("kowise/sources")
local Operations={}
Operations.names={sync="Sync",refresh="Recheck library",load_next="Load next batch",source="Load previews",
    download="Download",prepare="Resume article download",verify="Verify downloads",
    index="Index article text",export="Export notes"}
local localOnly={verify=true,index=true,export=true}
local preview={load_next=true,source=true}
local normal={sync=true,refresh=true}

function Operations.new(c,kind,ids,view)
    assert(Operations.names[kind])
    if kind=="download" then assert(type(ids)=="table" and #ids>0 and #ids<=100) end
    local plan={kind=kind,ids=ids,scope=c.config.downloads.selection,
        cap=c.config.library.preview_limit,source=c.config.source,phase="preview"}
    if preview[kind] then
        plan.section=Sources.section(view and view.location)
    elseif normal[kind] then
        local sync=c.config.sync
        plan.send,plan.export,plan.progress=sync.local_changes,sync.local_changes,sync.reading_position
    else plan.phase="files" end
    return plan
end

function Operations.online(plan)
    return not localOnly[plan.kind] and plan.phase~="verify"
end

function Operations.compatible(c,plan)
    if localOnly[plan.kind] then return true end
    return plan.cap==c.config.library.preview_limit and plan.source==c.config.source
        and plan.scope==c.config.downloads.selection
end

function Operations.discard(c)
    local plan=c:state("paused_job")
    if not plan then return end
    c.db:transaction(function()
        if plan.phase=="preview" then
            -- Do not let a later manual sync pick up a discarded next batch.
            c:discardScan(plan.section or "library")
        end
        c:saveState("paused_job",nil)
    end)
end

function Operations.options(host,plan,resuming)
    local c,kind=host.catalog,plan.kind
    local options={plan=plan,files=host.files,resuming=resuming,
        current=Position.supported(host.managed) and host.managed.id or nil,
        full=(kind=="source" or kind=="refresh") and not (resuming and plan.cursorSaved),
        next_batch=kind=="load_next",metadata_only=preview[kind]}
    if normal[kind] and (plan.phase=="preview" or plan.phase=="changes") then
        local sync=c.config.sync
        options.send=plan.send and sync.local_changes
        options.export=plan.export and sync.local_changes
        options.progress=plan.progress and sync.reading_position
    end
    return options
end

function Operations.execute(job,active,options,token)
    local c,files=job.catalog,options.files
    local plan=options.plan
    local kind=plan.kind
    local total,completed
    local function task(text,fn,op)
        local data=Runner.task(job,active,{op=op or "local",label=text,total=total,completed=completed},fn)
        if active() and not data then error("Worker stopped") end
        return data
    end
    local function process(text,fn)
        if kind=="index" then text="Indexing "..completed.." of "..total end
        return task(text,function()
            return fn(require("kowise/transport").fetch)
        end,"render")
    end
    if kind=="index" then
        c:ensureIndex()
        if not c.config.library.index_article_text then c.config:set("library","index_article_text",true) end
        local counts=c:indexStatus()
        completed,total=counts.done,counts.total
        local after
        repeat
            local n
            n,after=files:indexPending(8,after,process)
            completed=completed+n
        until not active() or not after
        counts=c:indexStatus()
        return {message=("Indexed %d of %d articles"):format(counts.done,counts.total)}
    elseif kind=="export" then
        return require("kowise/export").write(c,files.root,function(n)
            job:report({op="export",label="Exporting "..n.." articles"})
            return Runner.yield(job,active)
        end)
    end
    local result={ready=0,failed=0,sent=0}
    if Operations.online(plan) then
        if kind=="prepare" and not options.resuming then files:retry(plan.scope,true) end
        local request=Runner.new(c,Runner.worker(token,active,job))
        options.process=process
        options.onBatchItem=function(id,completed,total)
            job:report({op="body",id=id,completed=completed,total=total})
        end
        -- Keep the checkpoint on a rate limit. Resume runs normal conflict
        -- checks again instead of replaying the rejected request body.
        local limited
        local sync=Sync.new(c,function(q)
            local response=request(q)
            limited=response.code==429
            return response
        end)
        if plan.phase~="tags" then
            result=sync:run(options)
            if limited and result.error then result.partial,result.error=result.error,nil end
            if result.error or result.partial or not active() then return result end
        end
        if normal[kind] then
            local err=sync:refreshTags(plan)
            if err=="Paused" then result.error=err
            elseif limited and err then result.partial=err
            elseif err then result.message="Tag list incomplete: "..err end
        end
    end
    if kind=="prepare" and plan.phase=="verify" then
        result.error=files:trim(process)
        if result.error then return result end
    end
    if kind=="verify" or kind=="prepare" then
        plan.phase="verify"
        c:saveState("paused_job",plan)
        local scope=kind=="prepare" and plan.scope or nil
        total=scope and files:counts(scope).ready or files:copyCount()
        local failed,err,checked=files:verify(plan,function(rows,n)
            completed=n
            return task("Verifying downloads: "..n.." checked",function()
                return require("kowise/files").checkBatch(rows,files.checks)
            end)
        end,scope)
        result.error=err
        if scope then
            local stats=files:counts(scope)
            result.message=("%d checked, %d still needed"):format(checked or 0,stats.total-stats.ready)
        else result.message=("%d checked, %d need attention"):format(checked or 0,failed) end
    end
    return result
end
return Operations
