local Options=require("kowise/options")
local bodyPageSize=5

local function batchable(job)
    return job and (job.priority or 0)==0 and (job.pinned or 0)==0
end

return function(sync)
    local plan,files=sync.plan,sync.files
    local scope,list=plan.scope,plan.ids
    files:recover()
    -- Checkpoint the ID before saving. If power failed after publication,
    -- recover the outcome from SQLite before selecting the remaining work.
    local function count(state)
        if state=="ready" then plan.ready=plan.ready+1 end
        if state=="failed" then plan.failed=plan.failed+1 end
        plan.saving=nil
    end
    if plan.saving then count(sync.c:detail(plan.saving).state) end
    if plan.kind=="prepare" and not plan.retried then
        files:retry(scope,true)
        plan.retried=true
        sync:checkpoint()
    end
    local cap=sync.c.config.library.preview_limit
    -- Keep a one-off download readable until the next sync.
    local keep=list and #list==1 and list[1]
    local err=files:trim(sync.process,nil,keep)
    if err then return err end
    local remaining=list and #list or files:counts(scope).eligible
    local completed=plan.ready+plan.failed
    local total=list and #list or completed+remaining
    local function take(job,raw,oversize)
        plan.saving=job.id
        sync:checkpoint()
        local ok,reason,status
        if raw and raw.id==job.id then
            ok,reason,status=files:save(raw,sync.request,sync.process)
        else
            files:fail(job.id,oversize and "Article exceeds size limit" or "No matching document in Reader")
        end
        if status=="budget" then
            local before=files:usage()
            local stopped=files:trim(sync.process,raw.id,keep)
            if stopped then return stopped end
            if files:usage()<before then
                files:recover()
                ok,reason,status=files:save(raw,sync.request,sync.process)
            end
        end
        if ok or not status then
            count(ok and "ready" or "failed")
            completed,remaining=completed+1,remaining-1
        end
        if status then return {status=status,message=reason} end
        if ok then return files:trim(sync.process,nil,keep,job.location) end
    end
    local tried={}
    local function batchScan(job)
        if not batchable(job) or (scope~="active" and scope~="library") then return end
        local location=job.location
        if tried[location] or remaining<2 then return end
        tried[location]=true

        local key="body_scan_"..location
        if plan[key]~=nil then return plan[key] end
        if remaining<2*bodyPageSize then return end

        -- Only an unrestricted inventory can reuse a location cursor across syncs.
        local limit=location=="archive" and "archived_count" or "recent_count"
        if cap==0 and sync.c.config.downloads[limit]==0 then
            if not files:dense(location) then return end
            return sync.c:state(key) or {seen={}}
        end

        -- A limited selection gets at most one page per five eligible IDs.
        -- Keep the cursor and the remaining budget with this task only.
        local count=files:batchCount(scope,location)
        if count<2*bodyPageSize then return end
        return {seen={},pagesLeft=math.floor(count/bodyPageSize)}
    end
    local function batches(location,state)
        local key="body_scan_"..location
        local function checkpoint(nextState)
            if not state.pagesLeft then return sync.c:saveState(key,nextState) end
            plan[key]=nextState or false -- Resume must not restart a sparse scan.
            sync:checkpoint()
        end
        while true do
            local rows,response=sync:page({op="batch",location=location,cursor=state.cursor,page_size=bodyPageSize,
                completed=completed,total=total,
                label=("Preparing %s (%d / %d)"):format(Options.locations[location],completed,total)})
            if not rows then
                if response.oversize or response.code==400 or response.code==410 then break end
                return response
            end
            local matches=0
            for _,raw in ipairs(rows) do
                -- The selection can change while a request or conversion is running.
                local job=files:jobs(scope,1,raw.id)[1]
                if batchable(job) and job.location==location and raw.location==location then
                    if sync.job then sync.job:report({op="body",id=raw.id,completed=completed,total=total}) end
                    local err=take(job,raw)
                    if err then return err end
                    matches=matches+1
                    if remaining<=0 then break end
                end
            end
            -- One match costs as many requests as asking for it directly.
            if state.pagesLeft then
                state.pagesLeft=state.pagesLeft-1
                if matches<2 or state.pagesLeft==0 then break end
            end
            local cursor=response.data.nextPageCursor
            if remaining<=0 or type(cursor)~="string" or cursor=="" or state.seen[cursor] then break end
            state.seen[cursor]=true
            state.cursor=cursor
            checkpoint(state)
        end
        checkpoint(nil)
    end
    local function single(job)
        local rows,r=sync:page({op="body",id=job.id,cap=Options.bytes(Options.limits.article_mb.max+1),
            completed=completed,total=total,label="Downloading: "..plan.ready.." ready"})
        if not rows and not r.oversize then return r end
        return take(job,rows and rows[1],r.oversize)
    end
    if list then
        for _,id in ipairs(list) do
            local job=files:jobs(scope,1,id)[1]
            if job then
                local stop=single(job)
                if stop then return stop end
            end
        end
        return
    end
    while remaining>0 do
        local job=files:jobs(scope,1)[1]
        if not job then return end
        local scan=batchScan(job)
        local stop
        if scan then stop=batches(job.location,scan) else stop=single(job) end
        if stop then return stop end
    end
end
