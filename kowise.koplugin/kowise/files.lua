local State=require("kowise/file_state")
local sha256=require("ffi/sha2").sha256
local Content=require("kowise/content")
local Selection=require("kowise/selection")
local Options=require("kowise/options")
local coverLimit=Options.bytes(6)
local Files={}
Files.__index=Files

function Files.new(c,root,free,checks)
    return setmetatable({c=c,db=c.db,root=root,free=free,checks=checks or {}},Files)
end

local function size(path)
    local f=io.open(path,"rb")
    if not f then return end
    local bytes=f:seek("end")
    f:close()
    return bytes
end
local function digest(path)
    local f=io.open(path,"rb")
    if not f then return end
    local hash=sha256()
    while true do
        local s=f:read(65536)
        if not s then break end
        hash(s)
    end
    f:close()
    return hash()
end
local function write(path,data)
    local f=io.open(path,"wb")
    if not f then return false end
    local ok=f:write(data) and f:flush()
    return f:close() and ok
end

function Files:readable(id,reopen)
    local row=self.db:one("SELECT * FROM files WHERE id=?",id)
    if not row or row.state~="ready" and not (reopen and row.state=="attention") then return nil,"No local copy" end
    if size(row.path)~=row.bytes then
        if not self.free() then return nil,"Storage unavailable" end
        self.db:query("UPDATE files SET state='missing',reason='File missing or changed' WHERE id=?",id)
        return nil,"File missing or changed"
    end
    return row.path
end
function Files:beginOpen(path,reason)
    -- Clear this durable marker only after KOReader has opened this exact
    -- file. A crash or rejected provider must not leave it marked ready.
    self.db:query([[UPDATE files SET state='attention',opened=0,reason=?
        WHERE path=? AND state IN ('ready','attention')]],reason or "Open did not finish. Tap to try again.",path)
end
function Files:opened(path)
    self.db:query([[UPDATE files SET state='ready',opened=1,reason=NULL
        WHERE path=? AND state IN ('ready','attention')]],path)
end
function Files:fail(id,reason)
    self.db:query([[INSERT INTO files(id,state,reason) VALUES(?,'failed',?)
        ON CONFLICT(id) DO UPDATE SET state='failed',reason=excluded.reason WHERE files.state!='ready']],id,reason)
    return nil,reason
end

local function ownedStage(root,path)
    if type(path)~="string" or path:sub(1,#root+1)~=root.."/" then return end
    local name=path:sub(#root+2):gsub("%.part%.pdf$",".part"):match("^([%da-f]+)%.part$")
    if name and #name==32 then return root.."/"..name end
end

local clearCover="UPDATE files SET cover=NULL,cover_bytes=NULL,cover_digest=NULL WHERE id=?"

-- Remove only recorded cover files whose contents have not changed.
function Files:discardCover(id)
    local r=self.db:one([[SELECT cover AS path,cover_bytes AS bytes,cover_digest AS digest
        FROM files WHERE id=? AND cover IS NOT NULL]],id)
    if not r then return true end
    local name=r.path:sub(#self.root+2)
    local stem=name:match("^([%da-f]+)%.cover%.%a+$")
    if stem and #stem==32 and r.path==self.root.."/"..name and size(r.path)==r.bytes and digest(r.path)==r.digest then
        if not os.remove(r.path) then return false end
    end
    self.db:query(clearCover,id)
    return true
end
function Files:usage()
    return self.db:one([[SELECT
        coalesce(sum(CASE WHEN state IN ('ready','attention','staged','removing') THEN bytes END),0)
        +coalesce(sum(cover_bytes),0) AS n FROM files]]).n
end
function Files:remaining()
    local cap=Options.bytes(self.c.config.downloads.storage_mb)
    if cap==0 then return math.huge end
    return math.max(0,cap-self:usage())
end

function Files:publish(id,fresh,process)
    local job=assert(self.db:one("SELECT * FROM files WHERE id=? AND state='staged'",id))
    local path=job.target
    local prefix=ownedStage(self.root,job.staging)
    if not prefix or (job.kind~="html" and job.kind~="pdf" and job.kind~="epub")
        or path~=prefix.."."..job.kind then return nil,"Unknown staging path" end
    -- A fresh download already has a digest from the write or readback.
    -- After a restart, verify whichever side of the rename survived.
    if size(path) then
        if fresh or size(path)~=job.bytes or digest(path)~=job.digest then return nil,"Verify download target" end
    else
        if size(job.staging)~=job.bytes or not fresh and digest(job.staging)~=job.digest then
            return nil,"Verify staged file"
        end
        if not os.rename(job.staging,path) then return nil,"Cannot publish download" end
    end
    self.db:query([[UPDATE files SET state='ready',path=target,staging=NULL,target=NULL,reason=NULL,
        text_row=NULL,opened=0 WHERE id=?]],id)
    -- Indexing is disposable. A failed index write cannot invalidate the book.
    if job.kind=="html" and self.c.config.library.index_article_text and self.c:hasFTS() then pcall(self.indexFile,self,id,path,process) end
    return true
end
function Files:recover()
    if not self.free() then return end
    self:recoverRemoval()
    for _,job in ipairs(self.db:query("SELECT id FROM files WHERE state='staged'")) do
        local ok,reason=self:publish(job.id)
        if not ok then self:fail(job.id,reason) end
    end
    local abandoned=self.db:query([[SELECT id,staging FROM files WHERE staging IS NOT NULL AND target IS NULL
        AND state IN ('fetching','queued','failed')]])
    for _,job in ipairs(abandoned) do
        if ownedStage(self.root,job.staging) then
            if size(job.staging) then os.remove(job.staging) end
            self:discardCover(job.id)
            self.db:query([[UPDATE files SET staging=NULL,
                state=CASE WHEN state='fetching' THEN 'queued' ELSE state END WHERE id=?]],job.id)
        end
    end
end

-- Only plain data goes to the child. Keep conversion, inline image I/O
-- and checksum calculation together so large HTML never crosses back.
local function render(raw,stage,config,fetch)
    local media=fetch and config.budget>0 and require("kowise/media").new(fetch,config.budget)
    local image=media and function(url,bytes)return media:embed(url,bytes)end
    local html,err,omitted,oversize=Content.article(raw,image,config.formatting,config.cap)
    if media and media.paused then return {status="paused",error="Paused"} end
    if not html then return {error=err,oversize=oversize} end
    if not write(stage,html) or size(stage)~=#html then return {status="storage",error="Write failed"} end
    return {omitted=config.budget==0 and 0 or omitted,digest=digest(stage)}
end

-- A blocked download stays eligible. Only a permanent item failure calls fail().
local function blocked(budget)
    if budget then return nil,"Storage budget reached","budget" end
    return nil,"Storage unavailable or low","storage"
end

function Files:save(raw,request,process)
    local id=raw.id
    local current=self.db:one("SELECT * FROM files WHERE id=?",id)
    if current and current.state=="ready" then return true end
    if current and current.state=="attention" then return nil,current.reason end
    if current and current.state=="staged" then return self:publish(id) end
    local doc=self.db:one("SELECT category FROM documents WHERE id=?",id)
    if not doc or doc.category~=raw.category or type(raw.parent_id)=="string" and raw.parent_id~="" then
        return self:fail(id,"Document type changed. Refresh library.")
    end
    local space=self.free()
    if not space or space<272*1024*1024 then return blocked() end
    local room=self:remaining()
    if room==0 then return blocked(true) end
    local safe=math.min(room,space-256*1024*1024)
    local kind="html"
    local name=self.db:one("SELECT lower(hex(randomblob(16))) AS name").name
    local stage=self.root.."/"..name..(raw.category=="pdf" and ".part.pdf" or ".part")
    if size(stage) then return self:fail(id,"Staging collision") end
    self.db:query([[INSERT INTO files(id,state,staging) VALUES(?,'fetching',?)
        ON CONFLICT(id) DO UPDATE SET state='fetching',staging=excluded.staging,target=NULL]],id,stage)
    if not self:discardCover(id) then return self:fail(id,"Could not replace cover") end
    local omitted,streamDigest
    local downloads=self.c.config.downloads
    if raw.category=="pdf" or raw.category=="epub" then
        kind=raw.category
        local url=raw.raw_source_url
        if type(url)~="string" or url=="" then
            if kind=="pdf" and downloads.external then url=raw.source_url end
            if type(url)~="string" or url=="" then return self:fail(id,"No original available") end
        end
        local original=Options.bytes(downloads.original_mb)
        local cap=math.min(original,safe)
        local result=request({op="raw",url=url,path=stage,cap=cap,
            label="Saving "..kind:upper()})
        -- One unavailable original must not block other downloads.
        if result.status then return nil,result.reason or "Download interrupted",result.status end
        if (result.oversize or result.bytes and result.bytes>cap) and cap<original then
            os.remove(stage)
            return blocked(cap==room)
        end
        streamDigest=result.digest
        if result.code~=200 or not result.bytes or result.bytes>cap or size(stage)~=result.bytes or not Content.original(stage,kind)
            or kind=="pdf" and self.checks.pdf and not self.checks.pdf(stage) then
            os.remove(stage)
            return self:fail(id,result.reason or "Invalid or incomplete "..kind:upper())
        end
    else
        local article=Options.bytes(downloads.article_mb)
        local config={cap=math.min(article,safe),formatting=self.c.config.reading.simplify_formatting,
            budget=downloads.external and Options.bytes(downloads.images_mb) or 0}
        local function convert(fetch)return render(raw,stage,config,fetch)end
        local result
        if process then result=process("Preparing article",convert) else result=convert(request) end
        if not result then return nil,"Paused","paused" end
        if result.status then return nil,result.error,result.status end
        if result.oversize and config.cap<article then return blocked(config.cap==room) end
        if result.error then return self:fail(id,result.error) end
        omitted,streamDigest=result.omitted,result.digest
    end
    local target=self.root.."/"..name.."."..kind
    if self.checks.provider and not self.checks.provider(target) then
        os.remove(stage)
        return self:fail(id,"No KOReader provider for this format")
    end
    local hash=streamDigest or digest(stage)
    if not hash then return self:fail(id,"Could not verify file") end
    local coverPaused=false
    if request and downloads.external and raw.image_url then
        local media=require("kowise/media").new(request,coverLimit)
        local data,suffix=media:fetch(raw.image_url,true,safe-size(stage),process)
        coverPaused=media.paused
        if data then
            local cover=self.root.."/"..name..".cover."..suffix
            if not size(cover) then
                -- Record ownership before writing so recovery can clean up an interrupted save.
                self.db:query("UPDATE files SET cover=?,cover_bytes=?,cover_digest=? WHERE id=?",
                    cover,#data,sha256(data),id)
                if not write(cover,data) or size(cover)~=#data then
                    os.remove(cover)
                    self.db:query(clearCover,id)
                end
            end
        end
    end
    self.db:query([[UPDATE files SET state='staged',bytes=?,digest=?,kind=?,target=?,media=? WHERE id=?]],
        size(stage),hash,kind,target,omitted,id)
    local ok,why=self:publish(id,true,process)
    if coverPaused then return ok,"Paused","paused" end
    return ok,why
end
-- Freeze the preview's IDs and order. Explicit requests survive refreshes
-- and are the only way to fetch a deliberately removed copy again.
function Files:enqueue(ids)
    assert(#ids<=100)
    local queued={}
    self.db:transaction(function()
        local top=self.db:one("SELECT coalesce(max(priority),0) AS n FROM files").n
        for i,id in ipairs(ids) do
            self.db:query([[INSERT INTO files(id,state,priority)
                SELECT id,'queued',? FROM documents WHERE id=?
                ON CONFLICT(id) DO UPDATE SET state='queued',priority=excluded.priority,reason=NULL
                WHERE files.state IN ]]..State.requestable,
                top+#ids-i+1,id)
            if self.db:one("SELECT changes() AS n").n>0 then queued[#queued+1]=id end
        end
    end)
    return queued
end
function Files:queue(id)
    return self:enqueue({id})
end
-- Explicit downloads keep their priority through publication and resume.
-- Only a new library sync releases completed requests for cleanup.
function Files:clearCompletedPriorities()
    self.db:query("UPDATE files SET priority=0 WHERE state='ready' AND priority>0")
end
function Files:pin(id,pinned)
    self.db:query([[INSERT INTO files(id,state,pinned) VALUES(?,'idle',?)
        ON CONFLICT(id) DO UPDATE SET pinned=excluded.pinned,
        state=CASE WHEN excluded.pinned=1 AND files.state='removed' THEN 'idle' ELSE files.state END,
        reason=CASE WHEN excluded.pinned=1 AND files.state='removed' THEN NULL ELSE files.reason END]],id,pinned and 1 or 0)
end

function Files:counts(scope)
    return self.db:one([[SELECT count(*) AS total,
        coalesce(sum(CASE WHEN f.state='ready' THEN f.bytes END),0) AS bytes,
        count(CASE WHEN f.state='ready' THEN 1 END) AS ready,
        count(CASE WHEN f.state='ready' AND f.media>0 THEN 1 END) AS partial,
        count(CASE WHEN ]]..State.problem..[[ THEN 1 END) AS failed,
        count(CASE WHEN ]]..State.automatic..[[ THEN 1 END) AS eligible,
        count(CASE WHEN f.state IN ('failed','missing') THEN 1 END) AS retryable,
        count(CASE WHEN f.state='queued' THEN 1 END) AS queued
        FROM documents d LEFT JOIN files f ON f.id=d.id WHERE ]]..Selection.downloads(scope,self.c))
end

function Files:dense(location)
    local counts=self.db:one([[SELECT count(*) AS total,
        count(CASE WHEN coalesce(f.state,'idle') IN ('idle','fetching') THEN 1 END) AS missing
        FROM documents d LEFT JOIN files f ON f.id=d.id WHERE d.location=?]],location)
    return counts.missing>=10 and counts.missing>=counts.total/3
end

local function eligibleFiles(c,scope)
    return [[ FROM documents d
        LEFT JOIN files f ON f.id=d.id WHERE ]]..Selection.downloads(scope,c)..[[
        AND ]]..State.automatic
end

function Files:batchCount(scope,location)
    return self.db:one("SELECT count(*) AS n"..eligibleFiles(self.c,scope)..[[
        AND d.location=? AND coalesce(f.priority,0)=0 AND coalesce(f.pinned,0)=0]],location).n
end

function Files:jobs(scope,limit,id)
    local sql="SELECT d.id,d.location,f.priority,f.pinned"..eligibleFiles(self.c,scope)
    if id then return self.db:query(sql.." AND d.id=?",id) end
    return self.db:query(sql..[[ ORDER BY coalesce(f.priority,0) DESC,coalesce(f.pinned,0) DESC,
        CASE WHEN d.local_progress>0 AND d.local_progress<1 THEN 0
             WHEN d.location='shortlist' OR EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name='shortlist') THEN 1
             WHEN d.location='archive' THEN 3 ELSE 2 END,
        d.saved DESC,d.id LIMIT ?]],limit)
end

function Files:retry(scope,includeMissing)
    local selected=Selection.downloads(scope or self.c.config.downloads.selection,self.c)
    local filter=includeMissing and "state IN ('failed','missing')" or "state='failed'"
    self.db:query([[UPDATE files SET state='queued',reason=NULL WHERE ]]..filter..[[
        AND id IN (SELECT d.id FROM documents d JOIN files f ON f.id=d.id WHERE ]]..selected..")")
    return self.db:one("SELECT changes() AS n").n
end
function Files.checkBatch(rows,checks)
    local missing={}
    for _,row in ipairs(rows) do
        if size(row.path)~=row.bytes or row.digest and digest(row.path)~=row.digest
            or row.kind~="html" and not Content.original(row.path,row.kind)
            or checks and checks.provider and not checks.provider(row.path)
            or row.kind=="pdf" and checks and checks.pdf and not checks.pdf(row.path) then
            missing[#missing+1]=row.id
        end
    end
    return missing
end

function Files:verify(plan,worker,scope,checkpoint)
    local after,count,checked=plan.after or "",plan.failures or 0,plan.checked or 0
    repeat
        local filter=scope and " AND "..Selection.downloads(scope,self.c) or ""
        local rows=self.db:query([[SELECT f.id,f.path,f.bytes,f.digest,f.kind FROM files f
            JOIN documents d ON d.id=f.id WHERE f.state='ready' AND f.id>?]]..filter..
            " ORDER BY f.id LIMIT 32",after)
        if #rows==0 then break end
        local missing
        if worker then missing=worker(rows,checked) else missing=Files.checkBatch(rows,self.checks) end
        if not missing then return count,{status="paused",message="Paused"} end
        if not self.free() then return count,{status="storage",message="Storage unavailable"} end
        self.db:transaction(function()
            for _,id in ipairs(missing) do
                local r=self.db:one("SELECT path FROM files WHERE id=? AND state='ready'",id)
                if r and size(r.path) then
                    self:beginOpen(r.path,"Verification failed. Existing copy retained.")
                elseif r then
                    self.db:query("UPDATE files SET state='missing',reason='File missing' WHERE id=?",id)
                end
            end
            after,count,checked=rows[#rows].id,count+#missing,checked+#rows
            plan.after,plan.failures,plan.checked=after,count,checked
            if checkpoint then checkpoint() end
        end)
    until #rows<32
    return count,nil,checked
end

function Files:copyCount()
    return self.db:one("SELECT count(*) AS n FROM files WHERE state IN ('ready','attention')").n
end

-- Metadata edits and remote highlights don't depend on the downloaded copy.
local rotationChecks=[[ AND f.priority=0
    AND (d.local_progress IN (0,1) OR (d.local_progress IS NULL AND f.opened=0))
    AND NOT EXISTS(SELECT 1 FROM notebook WHERE parent=d.id AND status!='remote' AND has_anchor=1)]]
local manualChecks=[[ AND f.opened=0 AND d.last_local IS NULL
    AND NOT EXISTS(SELECT 1 FROM changes WHERE id=d.id)
    AND NOT EXISTS(SELECT 1 FROM notebook WHERE parent=d.id)]]

local function candidate(self,id,rotate)
    local query=[[SELECT d.id,d.title,f.path,f.bytes,f.kind,f.digest,f.text_row,f.opened FROM files f
        JOIN documents d ON d.id=f.id WHERE d.id=? AND f.state='ready'
        AND f.pinned=0 AND f.digest IS NOT NULL]]
    local r=self.db:one(query..(rotate and rotationChecks or manualChecks),id)
    if not r or not r.path or not self.free() then return end
    local unmarked=false
    if rotate then
        local annotated=self.c:state("annotations:"..r.path)
        if annotated then return end
        if r.opened==1 and annotated==nil then return end
        unmarked=annotated==false
    end
    local name,kind=r.path:match("/([%da-f]+)%.(%a+)$")
    if not name or #name~=32 or kind~=r.kind or r.path~=self.root.."/"..name.."."..kind
        or not self.checks.protected or self.checks.protected(r.path,unmarked) then return end
    if size(r.path)~=r.bytes then return end
    return r
end
function Files:removable(id,rotate,process)
    local r=candidate(self,id,rotate)
    if not r then return end
    if process then
        local result=process("Checking old download",function()return {digest=digest(r.path)}end)
        if not result then return nil,{status="paused",message="Paused"} end
        if result.digest~=r.digest then return end
        -- The reader can open, annotate or pin the file while hashing runs.
        return candidate(self,id,rotate)
    elseif digest(r.path)~=r.digest then return end
    return r
end
function Files:finishRemoval(r)
    self:discardCover(r.id)
    self.db:transaction(function()
        self.c:saveState("annotations:"..r.path,nil)
        if r.text_row and self.c:hasFTS() then
            self.db:query("DELETE FROM article_index WHERE rowid=?",r.text_row)
        end
        -- Rotated copies may qualify again after a move or a limit change.
        self.db:query([[UPDATE files SET path=NULL,text_row=NULL,bytes=NULL,digest=NULL,priority=0,
            state=CASE WHEN reason='rotate' THEN 'idle' ELSE 'removed' END,
            reason=CASE WHEN reason='rotate' THEN NULL ELSE 'Removed locally. Restore to download again.' END
            WHERE id=? AND state='removing']],r.id)
    end)
end
function Files:recoverRemoval()
    for _,r in ipairs(self.db:query("SELECT id,path,text_row FROM files WHERE state='removing'")) do
        -- Never repeat a deletion on recovery. Permission errors are not absence.
        local h,_,errno=io.open(r.path,"rb")
        if h then h:close() end
        if not h and errno==2 then self:finishRemoval(r)
        else self.db:query([[UPDATE files SET state='attention',reason='Removal interrupted. Verify your copy.'
            WHERE id=?]],r.id) end
    end
end
function Files:removeCopy(preview,rotate,process)
    local r,err=self:removable(preview.id,rotate,process)
    if not r or r.path~=preview.path or r.digest~=preview.digest then return false,err end
    self.db:query([[UPDATE files SET state='removing',reason=?
        WHERE id=? AND path=? AND digest=? AND state='ready' AND pinned=0]],
        rotate and "rotate" or nil,r.id,r.path,r.digest)
    if self.db:one("SELECT changes() AS n").n~=1 then return false end
    if not os.remove(r.path) then
        self.db:query("UPDATE files SET state='ready',reason=NULL WHERE id=?",r.id)
        return false
    end
    self:finishRemoval(r)
    return true
end

-- Only published copies count. A pending replacement might never fit.
function Files:trim(process)
    for _,group in ipairs(Selection.groups) do
        local count=self.c.config.downloads[group.key]
        if count>0 then
            local rows=self.db:query([[SELECT d.id,f.path,f.digest FROM files f JOIN documents d ON d.id=f.id
                WHERE f.state='ready' AND f.pinned=0 AND ]]..group.where..
                " ORDER BY "..group.order.." LIMIT -1 OFFSET ?",count)
            for _,r in ipairs(rows) do
                local _,err=self:removeCopy(r,true,process)
                if err then return err end
            end
        end
    end
end

local function indexText(path)
    local h=io.open(path,"rb")
    if not h then return false end
    local size_bytes=h:seek("end")
    if not size_bytes or size_bytes>Options.bytes(Options.limits.article_mb.max) then h:close() return false end
    h:seek("set",0)
    local html=h:read(size_bytes) or ""
    h:close()
    -- Only Kowise's passive HTML can enter this index. Strip image tags
    -- (including any embedded data), then decode common text entities.
    local body=html:gsub("<style>.-</style>",""):gsub("<[^<>]*>"," "):gsub("&nbsp;"," "):gsub("&quot;",'"')
        :gsub("&lt;","<"):gsub("&gt;",">"):gsub("&amp;","&"):gsub("%s+"," ")
    return body
end
function Files:indexFile(id,path,process)
    if (self.free() or 0)<272*1024*1024 then return false end
    local body
    if process then
        local result=process("Indexing article",function()return {text=indexText(path)}end)
        if not result then return nil end
        body=result.text
    else body=indexText(path) end
    if not body or not self.db:one([[SELECT 1 FROM files WHERE id=? AND state='ready'
        AND path=? AND text_row IS NULL]],id,path) then return false end
    self.db:transaction(function()
        self.db:query("INSERT INTO article_index(body) VALUES(?)",body)
        self.db:query("UPDATE files SET text_row=last_insert_rowid() WHERE id=?",id)
    end)
    return true
end
function Files:indexPending(limit,after,process)
    if not self.c.config.library.index_article_text or not self.c:hasFTS() then return 0 end
    local rows=self.db:query([[SELECT id,path FROM files WHERE kind='html' AND state='ready'
        AND text_row IS NULL AND id>? ORDER BY id LIMIT ?]],after or "",limit)
    local n=0
    for _,row in ipairs(rows) do
        local done=self:indexFile(row.id,row.path,process)
        if done==nil then return n,nil,'Paused' end
        if done then n=n+1 end
    end
    return n,rows[#rows] and rows[#rows].id
end

return Files
