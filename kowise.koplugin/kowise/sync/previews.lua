local Sources=require("kowise/sources")
local json=require("dkjson")

local function pull(sync,section)
    local c=sync.c
    local plan=sync.plan
    local advance=plan.kind=="load_next"
    local full=(plan.kind=="source" or plan.kind=="refresh") and not plan.cursorSaved
    local prev=c:window(section)
    -- Publishing a batch may have committed just before the device stopped.
    if advance and plan.target and prev and prev.batch==plan.target then return end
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
    if scan and (full or (not advance and (scan.batch or 1)>1) or (scan.cap or 0)~=cap or scan.source~=source) then
        c:discardScan(section)
        scan=nil
    end
    if advance and (cap==0 or scan and (not prev or not prev.batch or scan.batch~=prev.batch+1)) then
        return sync:failure("Finish the current sync first")
    end
    if cap>0 and not scan then
        scan=c:beginWindow(cap,source,advance,section)
        if not scan then return sync:failure("No further batch available") end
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
        local rows,response=sync:page({op="list",cursor=stream.cursor,after=scan.after,location=stream.location,
            page_size=math.min(100,size),
            completed=scan.count,total=cap,
            label=cap>0 and ("Loading "..section..": "..scan.count.." / "..cap)
                or ("Updating library: "..scan.count.." received")})
        if not rows then
            if stream.cursor and (response.code==400 or response.code==410) then
                c:discardScan(section)
                if scan.batch and scan.batch>1 then
                    c:expireBatch(section)
                    return sync:failure("Batch expired. Sync now to refresh from the beginning.")
                end
            end
            return response
        end
        if cap==0 and not scan.cursor and response.date then
            scan.boundary=os.date("!%Y-%m-%dT%H:%M:%SZ",response.date-300)
        end
        local nextPage=response.data.nextPageCursor
        if nextPage==json.null or nextPage=="" then nextPage=nil end
        if nextPage and (type(nextPage)~="string" or nextPage==stream.cursor or stream.seen[nextPage]) then
            c:discardScan(section)
            return sync:failure("Invalid or repeated page cursor. Retry to restart the scan.")
        end
        if not plan.cursorSaved then
            plan.cursorSaved=true
            sync:checkpoint()
        end
        if cap>0 then
            local before=scan.count
            c:ingestWindow(rows,scan,stream,quota,nextPage)
            -- Bound a run of irrelevant pages, not a productive sync.
            stalled=scan.count==before and stalled+1 or 0
            if stalled>=4 and not scan.complete then
                return {status="paused",message=("Loaded %d of %d. Tap Resume to continue."):format(scan.count,cap)}
            end
        else
            if nextPage then scan.seen[nextPage]=true end
            scan.cursor=nextPage
            scan.count=scan.count+#rows
            scan.complete=not nextPage
            if scan.complete then
                scan.seen=nil
                scan.audit=not scan.after and os.time() or (prev and prev.audit)
            end
            c:ingest(rows,scan)
        end
    until scan.complete
end

return function(sync)
    local plan=sync.plan
    if sync.c.config.library.preview_limit==0 then return pull(sync,"library") end
    if plan.section then return pull(sync,plan.section) end
    local stop=pull(sync,"library")
    if stop then return stop end
    plan.section="feed"
    sync:checkpoint()
    return pull(sync,"feed")
end
