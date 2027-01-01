local Options=require("kowise/options")
local Sources=require("kowise/sources")
local json=require("dkjson")
local Sync={}
Sync.__index=Sync

function Sync.new(catalog,request)
    return setmetatable({c=catalog,request=request},Sync)
end

local function validPage(response,field)
    local data=response.data
    if response.code~=200 or type(data)~="table" or type(data.results)~="table" or data.results==json.null then
        return false
    end
    local mt=getmetatable(data.results)
    if mt and mt.__jsontype=="object" then return false end
    field=field or "id"
    for _,row in ipairs(data.results) do
        if type(row)~="table" or type(row[field])~="string" or row[field]=="" then return false end
    end
    return true
end

-- Tag names are independent of the article preview window. Publish each page
-- offline, retaining old suggestions until the last page has been received.
function Sync:refreshTags(plan)
    local c=self.c
    if plan.kind~="refresh" and plan.phase~="tags" and os.time()-(c:state("tags_updated") or 0)<86400 then return end
    plan.phase="tags"
    c:saveState("paused_job",plan)
    local seen={}
    repeat
        local r=self.request({op="tags",cursor=plan.tagCursor,label="Updating tag list"})
        if not validPage(r,"name") then return r.reason or "Invalid tag list" end
        local cursor=r.data.nextPageCursor
        if cursor==json.null or cursor=="" then cursor=nil end
        if cursor then
            if type(cursor)~="string" or cursor==plan.tagCursor or seen[cursor] then return "Invalid tag cursor" end
            seen[cursor]=true
        end
        c.db:transaction(function()
            if not plan.tagCursor then c.db:query("UPDATE reader_tags SET seen=0") end
            for _,tag in ipairs(r.data.results) do
                c.db:query("INSERT OR REPLACE INTO reader_tags VALUES(?,1)",tag.name)
            end
            if not cursor then
                c.db:query("DELETE FROM reader_tags WHERE seen=0")
                c:saveState("tags_updated",os.time())
            end
            plan.tagCursor=cursor
            c:saveState("paused_job",plan)
        end)
    until not plan.tagCursor
end

function Sync:pullSection(options,section)
    local c=self.c
    local plan,full,advance=options.plan,options.full,options.next_batch
    local prev=c:window(section)
    local scan=c:scan(section)
    local cap=c.config.library.preview_limit
    local source
    if cap>0 then source=Sources.forSection(c.config.source,section) end
    if source==false then
        if prev or scan then
            c.db:transaction(function()
                c:discardScan(section)
                c:clearBatches(section)
            end)
        end
        return
    end
    if scan and (full or (scan.cap or 0)~=cap or scan.source~=source) then
        c:discardScan(section)
        scan=nil
    end
    if advance and (cap==0 or scan and (not prev or not prev.batch or scan.batch~=prev.batch+1)) then
        return "Finish the current sync first"
    end
    if cap>0 and not scan then
        scan=c:beginWindow(cap,source,advance,section)
        if not scan then return "No further batch available" end
    elseif not scan then
        local after=not full and prev and prev.boundary
        if prev and prev.audit and os.time()-prev.audit>604800 then after=nil end
        scan={section=section,after=after or nil,count=0,seen={}}
    end
    local stalled=0
    repeat
        local stream,quota=scan,100
        if cap>0 then stream,quota,scan.turn,scan.round=Sources.nextPage(scan) end
        stream.seen=stream.seen or {}
        -- Mixed pages include Feed and annotations. Shrinking the request to
        -- the missing article count can turn the last few slots into many
        -- requests. ingestWindow saves the unused tail for the next batch.
        local size=quota+(stream.skip or 0)
        if cap>0 and not stream.location then size=cap end
        local response=self.request({op="list",cursor=stream.cursor,after=scan.after,location=stream.location,
            page_size=math.min(100,size),
            completed=scan.count,total=cap,
            label=cap>0 and ("Loading "..section..": "..scan.count.." / "..cap)
                or ("Updating library: "..scan.count.." received")})
        if not validPage(response) then
            if stream.cursor and (response.code==400 or response.code==410) then
                c:discardScan(section)
                if scan.batch and scan.batch>1 then
                    c:expireBatch(section)
                    return "Batch expired. Sync now to refresh from the beginning."
                end
            end
            return response.reason or "Invalid library page"
        end
        if cap==0 and not scan.cursor and response.date then
            scan.boundary=os.date("!%Y-%m-%dT%H:%M:%SZ",response.date-300)
        end
        local data=response.data
        local nextPage=data.nextPageCursor
        if nextPage==json.null or nextPage=="" then nextPage=nil end
        if nextPage and (type(nextPage)~="string" or nextPage==stream.cursor or stream.seen[nextPage]) then
            c:discardScan(section)
            return "Invalid or repeated page cursor. Retry to restart the scan."
        end
        if not plan.cursorSaved then
            plan.cursorSaved=true
            c:saveState("paused_job",plan)
        end
        if cap>0 then
            local before=scan.count
            c:ingestWindow(data.results,scan,stream,quota,nextPage)
            -- Bound a run of irrelevant pages, not a productive sync.
            stalled=scan.count==before and stalled+1 or 0
            if stalled>=4 and not scan.complete then
                return nil,("Loaded %d of %d. Tap Resume to continue."):format(scan.count,cap)
            end
        else
            if nextPage then scan.seen[nextPage]=true end
            scan.cursor=nextPage
            scan.count=scan.count+#data.results
            scan.complete=not nextPage
            if scan.complete then
                scan.seen=nil
                scan.audit=not scan.after and os.time() or (prev and prev.audit)
            end
            c:ingest(data.results,scan)
        end
    until scan.complete
end

function Sync:pull(options)
    local plan=options.plan
    if self.c.config.library.preview_limit==0 then return self:pullSection(options,"library") end
    if plan.section or options.next_batch then
        return self:pullSection(options,plan.section or "library")
    end
    -- Checkpoint the handoff so resuming Feed never reloads the library.
    local err,partial=self:pullSection(options,"library")
    if err or partial then return err,partial end
    plan.section="feed"
    self.c:saveState("paused_job",plan)
    return self:pullSection(options,"feed")
end

function Sync:run(options)
    local result={sent=0,ready=0,failed=0}
    local plan=options.plan
    local function phase(name)
        plan.phase=name
        self.c:saveState("paused_job",plan)
    end
    if plan.phase=="preview" then
        result.error,result.partial=self:pull(options)
        if result.error or result.partial or options.next_batch or options.metadata_only then return result end
        phase("changes")
    end
    if options.progress then
        local id=self.c:positionOutsideWindow(options.current,options.send)
        if id then
            local _,err=self:refresh(id)
            if err then result.error=err return result end
        end
    end
    if options.send or options.progress then
        for _,doc in ipairs(self.c:pendingDocuments(options.send,options.progress)) do
            result.error=self:send(doc.id,options,result)
            if result.error then return result end
        end
    end
    if options.export then
        for _,mark in ipairs(self.c:pendingMarks()) do
            result.error=self:exportMark(mark.key,result)
            if result.error then return result end
        end
    end
    if options.files then
        phase("files")
        result.error=self:download(options,result)
    end
    return result
end
local function mergeTags(base,wanted,current)
    local set,before={},{}
    for _,tag in ipairs(current) do set[tag]=true end
    for _,tag in ipairs(base) do before[tag]=true end
    for _,tag in ipairs(wanted) do
        if before[tag] then before[tag]=nil else set[tag]=true end
    end
    for tag in pairs(before) do set[tag]=nil end
    local output={}
    for tag in pairs(set) do output[#output+1]=tag end
    table.sort(output)
    return output
end

function Sync:refresh(id)
    local response=self.request({op="get",id=id,label="Checking Reader before syncing"})
    if not validPage(response) then return nil,response.reason or "Could not verify item" end
    local raw=response.data.results[1]
    if not raw or raw.id~=id or raw.parent_id and raw.parent_id~=json.null then return nil end
    self.c:ingest({raw})
    local current=self.c:detail(id).remote
    if current.updated_at and current.updated_at~=raw.updated_at then return nil end
    return current
end

local function matches(field,observed,expected)
    if observed=="null" then return false end
    if field=="reading_progress" then return tonumber(observed)>=tonumber(expected)-0.000001 end
    return observed==expected
end

function Sync:prepareChange(op,current,result)
    if not self.c:matchesChange(op) then return end
    local value=current and current[op.field]
    local observed=json.encode(value)
    local function review(reason)
        self.c:setChange(op,"review",reason,observed)
    end
    local function confirm()
        self.c:confirmChange(op,value)
        result.sent=result.sent+1
    end
    if value==nil then return review("Reader value unavailable or outdated") end
    if matches(op.field,observed,op.sent or op.wanted) then return confirm() end
    if op.state=="sending" then return review("Previous request could not be verified") end
    local desired=json.decode(op.wanted)
    if op.field=="tags" and op.base~="null" then
        desired=mergeTags(json.decode(op.base),desired,value)
        if observed==json.encode(desired) then return confirm() end
    elseif op.field=="reading_progress" then
        -- Both readers may have advanced offline. Keep the further position,
        -- but don't undo an explicit reset on Reader without review.
        if value<json.decode(op.base)-0.000001 then return review("Reader moved back") end
    elseif observed~=op.base then
        return review("Changed on another device")
    end

    return desired
end

function Sync:send(id,options,result)
    local c=self.c
    local edits=c:pendingEdits(id,options.send,options.progress)
    if #edits==0 then return end
    local current,err=self:refresh(id)
    if err then return err end
    local body={}
    for _,op in ipairs(edits) do
        body[op.field]=self:prepareChange(op,current,result)
    end
    if not next(body) then return end

    c:beginSend(id,body,current)
    local response=self.request({op="patch",id=id,body=body,label="Sending changes"})
    if response.unstarted or response.code==429 then
        c:unsent(id,body)
        return response.reason or "Upload paused"
    end
    if response.code==400 or response.code==404 then
        for field in pairs(body) do
            c:setChange({id=id,field=field},"review","Reader rejected the edit",json.encode(current[field]))
        end
        return
    end
    if response.code~=200 then
        -- A lost response may have reached Reader. Leave the exact values
        -- in 'sending' so the next sync checks them before any new write.
        return response.reason or "Changes awaiting verification"
    end
    current,err=self:refresh(id)
    if err then return err end
    for field,desired in pairs(body) do
        local op={id=id,field=field}
        local value=current and current[field]
        local observed=json.encode(value)
        if matches(field,observed,json.encode(desired)) then
            c:confirmChange(op,value)
            result.sent=result.sent+1
        else
            c:setChange(op,"review","Reader returned a different value",observed)
        end
    end
end

local bodyPageSize=5

local function batchable(job)
    return job and (job.priority or 0)==0 and (job.pinned or 0)==0
end

function Sync:download(options,result)
    local plan,files=options.plan,options.files
    local scope,list=plan.scope,plan.ids
    files:recover()
    local cap=self.c.config.library.preview_limit
    -- Keep a one-off download readable until the next sync.
    local keep=list and #list==1 and list[1]
    local err=files:trim(options.process,nil,keep)
    if err then return err end
    local remaining=list and #list or files:counts(scope).eligible
    local prior=plan.attempted or 0
    local total=list and #list or prior+remaining
    local function attempted()
        remaining=remaining-1
        plan.attempted=prior+result.ready+result.failed
        self.c:saveState("paused_job",plan)
    end
    local function take(raw,location)
        local ok,reason=files:save(raw,self.request,options.process)
        if not ok and reason=="Storage budget reached" then
            local before=files:usage()
            local stopped=files:trim(options.process,raw.id,keep)
            if stopped then return stopped end
            if files:usage()>=before then return reason end
            files:recover()
            ok,reason=files:save(raw,self.request,options.process)
        end
        if not ok and (reason=="Paused" or reason=="Storage budget reached"
            or reason=="Storage unavailable or low" or reason=="Write failed") then return reason end
        if ok then result.ready=result.ready+1 else result.failed=result.failed+1 end
        attempted()
        if reason=="Paused" then return reason end
        if ok then return files:trim(options.process,nil,keep,location) end
    end
    local tried={}
    local function batchScan(job)
        if list or not batchable(job) or (scope~="active" and scope~="library") then return end
        local location=job.location
        if tried[location] or remaining<2 then return end
        tried[location]=true

        local key="body_scan_"..location
        if plan[key]~=nil then return plan[key] end
        if remaining<2*bodyPageSize then return end

        -- Only an unrestricted inventory can reuse a location cursor across syncs.
        local limit=location=="archive" and "archived_count" or "recent_count"
        if cap==0 and self.c.config.downloads[limit]==0 then
            if not files:dense(location) then return end
            return self.c:state(key) or {seen={}}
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
            if not state.pagesLeft then return self.c:saveState(key,nextState) end
            plan[key]=nextState or false -- Resume must not restart a sparse scan.
            self.c:saveState("paused_job",plan)
        end
        while true do
            local response=self.request({op="batch",location=location,cursor=state.cursor,page_size=bodyPageSize,
                completed=plan.attempted or 0,total=total,
                label=("Preparing %s (%d / %d)"):format(Options.locations[location],plan.attempted or 0,total)})
            if not validPage(response) then
                if response.oversize or response.code==400 or response.code==410 then break end
                return response.reason or "Batch interrupted"
            end
            local matches=0
            for _,raw in ipairs(response.data.results) do
                -- The selection can change while a request or conversion is running.
                local job=files:jobs(scope,1,raw.id)[1]
                if batchable(job) and job.location==location and raw.location==location then
                    if options.onBatchItem then options.onBatchItem(raw.id,plan.attempted or 0,total) end
                    local err=take(raw,location)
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
    local i=0
    local function nextJob()
        if not list then return files:jobs(scope,1)[1] end
        while i<#list do
            i=i+1
            local job=files:jobs(scope,1,list[i])[1]
            if job then return job end
        end
    end
    while remaining>0 do
        local job=nextJob()
        if not job then break end
        local scan=batchScan(job)
        if scan then
            local err=batches(job.location,scan)
            if err then return err end
        else
            -- Allow space for the Reader JSON envelope around a large article.
            local response=self.request({op="body",id=job.id,cap=Options.bytes(Options.limits.article_mb.max+1),
                completed=prior+result.ready+result.failed,total=total,
                label="Downloading: "..result.ready.." ready"})
            if not validPage(response) and not response.oversize then return response.reason or "Download interrupted" end
            local raw=not response.oversize and response.data.results[1]
            if not raw or raw.id~=job.id then
                files:fail(job.id,response.oversize and "Article exceeds size limit" or "No matching document in Reader")
                result.failed=result.failed+1
                attempted()
            else
                local err=take(raw,job.location)
                if err then return err end
            end
        end
    end
end

function Sync:exportMark(key,result)
    local c=self.c
    local entry=c:pendingMark(key)
    if not entry then return end
    local function review()
        c:markStatus(entry.key,"review")
    end
    if c:hasOtherMark(entry) then return review() end
    local id=entry.external_id
    if not id then
        c:markStatus(entry.key,"sending")
        local r=self.request({op="highlight",body={parent_id=entry.parent,content=entry.passage},
            label="Sending highlight",stillValid=function()return c:matchesMark(entry,true)end})
        if r.unstarted or r.code==429 then
            c:markStatus(key,"queued")
            return r.reason or "Upload paused"
        end
        if (r.code~=200 and r.code~=201) or not r.data or type(r.data.id)~="string" then
            review()
            if r.code~=400 then return r.reason or "Highlight needs review" end
        elseif r.code==200 then
            -- An existing match may belong to a different occurrence.
            -- Do not claim ownership of its note, even if it is blank.
            c:markStatus(entry.key,"review",r.data.id)
        else
            id=r.data.id
            c:markStatus(entry.key,"note",id,"")
            entry.sent_note=""
        end
    end
    if id and c:matchesMark(entry) then
        local function read()
            local r=self.request({op="get",id=id,label="Checking highlight"})
            if not validPage(r) then return nil,r.reason or "Could not verify highlight" end
            local row=r.data.results[1]
            if not row or row.id~=id or row.parent_id~=entry.parent or row.category~="highlight" then return end
            -- An ID and parent alone do not prove which occurrence was
            -- linked. Missing, changed or conflicting text needs review.
            if row.content~=entry.passage then return end
            if row.notes==json.null then return "" end
            if type(row.notes)=="string" then return row.notes end
        end
        local current,err=read()
        if err then return err end
        if not c:matchesMark(entry) then return end
        if current~=entry.note and current==entry.sent_note and current~=nil then
            c:markStatus(entry.key,"sending")
            local r=self.request({op="patch",id=id,body={notes=entry.note},label="Sending highlight note",
                stillValid=function()return c:matchesMark(entry,true)end})
            if r.unstarted or r.code==429 then
                c:markStatus(key,"note")
                return r.reason or "Upload paused"
            end
            if r.code~=200 then review() return r.reason or "Highlight needs review" end
            -- A throttled verification must resume with a read of this child.
            c:markStatus(key,"note",id,entry.note)
            current,err=read()
            if err then return err end
        end
        if current==entry.note then
            c:markStatus(entry.key,"sent",id,current)
            result.sent=result.sent+1
        else review() end
    end
end

return Sync
