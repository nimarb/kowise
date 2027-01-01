local json=require("dkjson")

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

local function refresh(sync,id)
    local rows,err=sync:page({op="get",id=id,label="Checking Reader changes"})
    if not rows then return nil,err end
    local raw=rows[1]
    if not raw or raw.id~=id or raw.parent_id and raw.parent_id~=json.null then return nil end
    sync.c:ingest({raw})
    local current=sync.c:detail(id).remote
    if current.updated_at and current.updated_at~=raw.updated_at then return nil end
    return current
end

-- Keep a confirmation and its count in the same commit, even on power loss.
local function confirm(sync,op,value)
    local c=sync.c
    c.db:transaction(function()
        if op.key then c:markStatus(op.key,"sent",op.external_id,value)
        else c:confirmChange(op,value) end
        sync.plan.sent=sync.plan.sent+1
        sync:checkpoint()
    end)
end

-- The same decision applies before sending, on readback and after a restart.
-- An outstanding write can only be confirmed or sent to review.
local function reconcile(sync,op,current)
    local field=op.field
    local value=current and current[field]
    local observed=json.encode(value)
    local function review(reason)
        sync.c:setChange(op,"review",reason,observed)
    end
    if value==nil then return review("Reader value unavailable or outdated") end
    local expected=op.sent or op.wanted
    if observed==expected or field=="reading_progress" and value>=tonumber(expected)-0.000001 then
        return confirm(sync,op,value)
    end
    if op.sent or op.state=="sending" then return review("Reader returned a different value") end
    local desired=json.decode(op.wanted)
    if field=="tags" and op.base~="null" then
        desired=mergeTags(json.decode(op.base),desired,value)
        if observed==json.encode(desired) then return confirm(sync,op,value) end
    elseif field=="reading_progress" then
        -- Never undo an explicit reset on Reader without review.
        if value<tonumber(op.base)-0.000001 then return review("Reader moved back") end
    elseif observed~=op.base then
        return review("Changed on another device")
    end
    return desired
end

local function send(sync,id)
    local c=sync.c
    local edits=c:pendingEdits(id,sync.send,sync.progress)
    if #edits==0 then return end
    local current,err=refresh(sync,id)
    if err then return err end
    local body={}
    for _,op in ipairs(edits) do
        if c:matchesChange(op) then body[op.field]=reconcile(sync,op,current) end
    end
    if not next(body) then return end

    c:beginSend(id,body,current)
    local response=sync.request({op="patch",id=id,body=body,label="Sending changes"})
    if response.unstarted or response.code==429 then
        c:unsent(id,body)
        return sync:failure("Upload paused",response)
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
        return sync:failure("Changes awaiting verification",response)
    end
    current,err=refresh(sync,id)
    if err then return err end
    for field,desired in pairs(body) do
        reconcile(sync,{id=id,field=field,sent=json.encode(desired)},current)
    end
end

local function readNote(sync,entry)
    local rows,err=sync:page({op="get",id=entry.external_id,label="Checking highlight"})
    if not rows then return nil,err end
    local row=rows[1]
    if not row or row.id~=entry.external_id or row.parent_id~=entry.parent
        or row.category~="highlight" or row.content~=entry.passage then return end
    if row.notes==json.null then return "" end
    if type(row.notes)=="string" then return row.notes end
end

local function highlight(sync,key)
    local c=sync.c
    local entry=c:pendingMark(key)
    if not entry then return end
    if c:hasOtherMark(entry) then return c:markStatus(key,"review") end

    local function write(q)
        c:markStatus(key,"sending")
        q.stillValid=function()return c:matchesMark(entry,true)end
        local r=sync.request(q)
        if r.unstarted or r.code==429 then
            c:markStatus(key,entry.external_id and "note" or "queued")
            return nil,sync:failure("Upload paused",r)
        end
        return r
    end

    if not entry.external_id then
        local r,err=write({op="highlight",body={parent_id=entry.parent,content=entry.passage},label="Sending highlight"})
        if not r then return err end
        local id=r.data and r.data.id
        -- A pre-existing match may belong to a different occurrence.
        if r.code==200 and type(id)=="string" then return c:markStatus(key,"review",id) end
        if r.code~=201 or type(id)~="string" or id=="" then
            c:markStatus(key,"review")
            if r.code~=400 then return sync:failure("Highlight needs review",r) end
            return
        end
        entry.external_id,entry.sent_note=id,""
        c:markStatus(key,"note",id,"")
    end
    if not c:matchesMark(entry) then return end
    local current,err=readNote(sync,entry)
    if err then return err end
    if not c:matchesMark(entry) then return end
    if current==entry.note then return confirm(sync,entry,current) end
    if current==nil or current~=entry.sent_note then return c:markStatus(key,"review") end

    local r,stop=write({op="patch",id=entry.external_id,body={notes=entry.note},label="Sending highlight note"})
    if not r then return stop end
    if r.code~=200 then
        c:markStatus(key,"review")
        return sync:failure("Highlight needs review",r)
    end
    c:markStatus(key,"note",entry.external_id,entry.note)
    current,err=readNote(sync,entry)
    if err then return err end
    if current~=entry.note then return c:markStatus(key,"review") end
    confirm(sync,entry,current)
end

return function(sync)
    local c=sync.c
    if sync.progress then
        local id=c:positionOutsideWindow(sync.current,sync.send)
        if id then
            local _,err=refresh(sync,id)
            if err then return err end
        end
    end
    if not sync.send and not sync.progress then return end
    for _,doc in ipairs(c:pendingDocuments(sync.send,sync.progress)) do
        local err=send(sync,doc.id)
        if err then return err end
    end
    if not sync.send then return end
    for _,mark in ipairs(c:pendingMarks()) do
        local err=highlight(sync,mark.key)
        if err then return err end
    end
end
