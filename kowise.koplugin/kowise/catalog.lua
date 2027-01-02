local Position=require("kowise/position")
local Sources=require("kowise/sources")
local DB=require("kowise/db")
local json=require("dkjson")
local Selection=require("kowise/selection")
local Time=require("kowise/time")
local Catalog={}
Catalog.__index=Catalog

function Catalog.open(path,wal,config)
    local c=setmetatable({db=DB.open(path,wal),config=assert(config)},Catalog)
    if config.library.index_article_text and c:hasFTS() then c:ensureIndex() end
    return c
end
function Catalog:close() self.db:close() end
function Catalog:state(key)
    local r=self.db:one("SELECT value FROM device_state WHERE key=?",key)
    if r then return (json.decode(r.value)) end
    return nil
end
function Catalog:saveState(key,value)
    if value==nil then
        self.db:query("DELETE FROM device_state WHERE key=?",key)
    else
        self.db:query("INSERT OR REPLACE INTO device_state VALUES(?,?)",key,json.encode(value))
    end
end

local function str(value)
    if type(value)=="string" and value~="" then return value end
end
local function tagNames(tags)
    if type(tags)~="table" or tags==json.null then return end
    local seen,names={},{}
    for _,tag in pairs(tags) do
        local name=str(tag) or (type(tag)=="table" and str(tag.name))
        if not name then return end
        if not seen[name] then names[#names+1]=name seen[name]=true end
    end
    table.sort(names)
    return names
end

local function minutes(doc)
    local t=str(doc.reading_time) or ""
    local h,m=t:match("(%d+)%s*h"),t:match("(%d+)%s*m")
    if h or m then return (tonumber(h) or 0)*60+(tonumber(m) or 0) end
    local words=tonumber(doc.word_count)
    if words and words>0 then return math.ceil(words/240) end
end

function Catalog:project(id,refreshed)
    local r=self.db:one("SELECT remote,tags FROM documents WHERE id=?",id)
    local doc=json.decode(r.remote)
    local saved=Time.parse(doc.saved_at) or Time.parse(doc.created_at)
    local moved=Time.parse(doc.last_moved_at) or saved
    for _,op in ipairs(self.db:query("SELECT * FROM changes WHERE id=?",id)) do
        if refreshed and op.state=="review" then
            self.db:query("UPDATE changes SET observed=? WHERE id=? AND field=?",
                json.encode(doc[op.field]),id,op.field)
        end
        if op.field~="reading_progress" then doc[op.field]=json.decode(op.wanted) end
        if op.field=="location" then moved=op.at end
    end
    local tags=doc.tags or {}
    self.db:query([[UPDATE documents SET title=?,author=?,site=?,location=?,category=?,tags=?,notes=?,
        saved=?,moved=?,published=?,opened=?,minutes=?,progress=? WHERE id=?]],
        doc.title or "Untitled",doc.author,doc.site_name,doc.location,doc.category,json.encode(tags),
        doc.notes,saved,moved,Time.parse(doc.published_date),Time.parse(doc.last_opened_at),
        minutes(doc),tonumber(doc.reading_progress),id)
    if json.encode(tags)==r.tags then return end
    self.db:query("DELETE FROM labels WHERE document=?",id)
    for _,name in ipairs(tags) do self.db:query("INSERT INTO labels VALUES(?,?)",id,name) end
end

local fields={"title","author","summary","site_name","category","location","saved_at","created_at",
    "last_moved_at","published_date","last_opened_at","reading_time","notes","updated_at"}
local stableKeys={unpack(fields)}
for _,name in ipairs({"id","tags","word_count","reading_progress","seen"}) do stableKeys[#stableKeys+1]=name end
function Catalog:upsert(raw)
    local id=assert(str(raw.id),"missing document ID")
    if raw.category=="highlight" or raw.category=="note" or str(raw.parent_id) then
        if raw.category=="note" and str(raw.parent_id) then
            local body=str(raw.content) or str(raw.notes) or str(raw.title)
            if body then
                self.db:query("INSERT OR REPLACE INTO child_notes VALUES(?,?,?)",id,raw.parent_id,body)
            end
        elseif raw.category=="highlight" and str(raw.parent_id) then
            self.db:query([[INSERT OR REPLACE INTO notebook(key,parent,passage,note,external_id,status)
                VALUES(?,?,?,?,?,'remote')]],"remote:"..id,raw.parent_id,str(raw.content) or str(raw.title),
                str(raw.notes),id)
        end
        return
    end
    local doc={}
    for _,name in ipairs(fields) do doc[name]=str(raw[name]) end
    doc.id,doc.tags=id,tagNames(raw.tags)
    -- Reader accepts a boolean on UPDATE but returns timestamps on LIST.
    -- Omitted fields cannot confirm that an unseen edit succeeded.
    if doc.last_opened_at or str(raw.first_opened_at) then
        doc.seen=true
    elseif raw.last_opened_at==json.null and raw.first_opened_at==json.null then
        doc.seen=false
    end
    if raw.notes=="" or raw.notes==json.null then doc.notes="" end
    doc.word_count=tonumber(raw.word_count)
    local progress=tonumber(raw.reading_progress)
    if Position.valid(progress) then doc.reading_progress=progress end
    local stamp=Time.parse(raw.updated_at)
    -- Stable key order makes equality independent of the order in Reader's JSON.
    local encoded=json.encode(doc,{keyorder=stableKeys})
    self.db:query([[INSERT INTO documents(id,remote,updated) VALUES(?,?,?)
        ON CONFLICT(id) DO UPDATE SET remote=excluded.remote,updated=excluded.updated
        WHERE (documents.updated IS NULL OR excluded.updated>=documents.updated)
        AND documents.remote!=excluded.remote]],id,encoded,stamp)
    local changed=self.db:one("SELECT changes() AS n").n>0
    if changed then self:project(id,true) end
end
local function windowKey(section)
    return section=="feed" and "last_feed" or "last_sync"
end
function Catalog:window(section)
    return self:state(windowKey(section))
end
local function scanKey(section)
    return section=="feed" and "feed_scan" or "scan"
end
function Catalog:scan(section)
    return self:state(scanKey(section))
end
function Catalog:discardScan(section)
    local scan=self:scan(section)
    if not scan then return end
    self:saveState(scanKey(section),nil)
    if scan.slot then self.db:query("DELETE FROM library_window WHERE slot=?",scan.slot) end
end

-- Only unfinished work lives in scan. Publish the last completed page atomically.
local function checkpointScan(c,scan)
    if scan.complete then
        c:saveState(windowKey(scan.section),scan)
        c:saveState(scanKey(scan.section),nil)
    else
        c:saveState(scanKey(scan.section),scan)
    end
end

function Catalog:ingest(rows,checkpoint)
    self.db:transaction(function()
        for _,raw in ipairs(rows) do self:upsert(raw) end
        if checkpoint then checkpointScan(self,checkpoint) end
    end)
end

local function columns(c)
    return [[d.id,d.title,d.author,d.site,d.category,d.location,d.tags,d.notes,d.saved,d.moved,
    d.minutes,]]..Selection.progress(c)..[[ AS fraction,d.progress,
    coalesce(d.last_local,d.opened) AS last_read,f.path,f.bytes,f.kind,f.state,f.opened AS verified,f.reason,f.pinned,f.cover,f.media,
    (SELECT count(*) FROM changes c WHERE c.id=d.id) AS pending,
    (SELECT count(*) FROM changes c WHERE c.id=d.id AND (c.state!='queued' OR ]]..
        (c.config.sync.local_changes and "c.field!='reading_progress'" or "0").." OR "..
        (c.config.sync.reading_position and "c.field='reading_progress'" or "0")..")) AS waiting"
end
local join=" FROM documents d LEFT JOIN files f ON f.id=d.id "
local function unpackRow(r)
    if r then r.tags=json.decode(r.tags) end
    return r
end
function Catalog:detail(id)
    local row=unpackRow(self.db:one("SELECT "..columns(self)..[[,d.remote,
        (SELECT wanted FROM changes WHERE id=d.id AND field='seen') AS seen
        ]]..join.."WHERE d.id=?",id))
    if not row then return end
    row.remote=json.decode(row.remote)
    if row.seen then
        row.seen=json.decode(row.seen)
    else
        -- Older cached documents have only last_opened_at.
        row.seen=row.remote.seen==true or row.remote.last_opened_at~=nil
    end
    return row
end

function Catalog:count(view)
    local clause,args=Selection.matching(self,view)
    return self.db:one("SELECT count(*) AS n"..clause,unpack(args)).n
end

function Catalog:page(view)
    local clause,args,order=Selection.matching(self,view)
    local totals=self.db:one("SELECT count(*) AS n,count(CASE WHEN f.state='ready' THEN 1 END) AS offline"..clause,unpack(args))
    local total=totals.n
    local size=math.max(1,math.min(100,view.size or 5))
    local pages=math.max(1,math.ceil(total/size))
    local page=math.max(1,math.min(view.page or 1,pages))
    if view.anchor then
        args[#args+1]=view.anchor
        local pos=self.db:one("SELECT pos FROM (SELECT d.id,row_number() OVER (ORDER BY "..order..
            ") AS pos"..clause..") WHERE id=?",unpack(args))
        if pos then page=math.ceil(pos.pos/size) end
        args[#args]=nil
    end
    args[#args+1]=size
    args[#args+1]=(page-1)*size
    local rows=self.db:query("SELECT "..columns(self)..clause.." ORDER BY "..order.." LIMIT ? OFFSET ?",unpack(args))
    for _,r in ipairs(rows) do unpackRow(r) end
    return {rows=rows,count=total,offline=totals.offline,page=page,pages=pages}
end
local function tagPage(db,source,args,query,page,size,id)
    local from=" FROM ("..source..")"
    if query and query~="" then
        from=from.." WHERE instr(lower(name),lower(?))>0"
        args[#args+1]=query
    end
    local count=db:one("SELECT count(*) AS n"..from,unpack(args)).n
    local pages=math.max(1,math.ceil(count/size))
    page=math.min(pages,page)
    local order=""
    if id then
        order="name IN (SELECT name FROM labels WHERE document=?) DESC,"
        args[#args+1]=id
    end
    if query and query~="" then
        order=order.."instr(lower(name),lower(?)),"
        args[#args+1]=query
    end
    args[#args+1]=size
    args[#args+1]=(page-1)*size
    return db:query("SELECT *"..from.." ORDER BY "..order.."name COLLATE NOCASE,name LIMIT ? OFFSET ?",
        unpack(args)),page,pages
end
function Catalog:tags(view,query,page,size)
    local clause,args=Selection.matching(self,view)
    local sql="SELECT name,count(*) AS n FROM labels WHERE document IN (SELECT d.id"..clause..") GROUP BY name"
    return tagPage(self.db,sql,args,query,page,size)
end
function Catalog:tagSuggestions(id,query,page,size)
    -- Include local edits and older batches, even before a tag sync completes.
    local sql="SELECT name FROM reader_tags UNION SELECT name FROM labels"
    return tagPage(self.db,sql,{},query,page,size,id)
end
function Catalog:categories(view)
    local clause,args=Selection.matching(self,view)
    return self.db:query("SELECT d.category,count(*) AS n"..clause..
        " AND d.category IS NOT NULL GROUP BY d.category ORDER BY d.category",unpack(args))
end

function Catalog:resume()
    return unpackRow(self.db:one("SELECT "..columns(self)..join..[[
        WHERE f.state='ready' AND d.local_progress>0 AND d.local_progress<1 AND d.location!='archive'
        AND (]]..Selection.progress(self)..[[)<1
        ORDER BY d.last_local DESC,d.id LIMIT 1]]))
end

-- An article opened from an earlier batch can be absent from the latest
-- preview. Refresh at most one such ID. Pending uploads already read it.
function Catalog:positionOutsideWindow(current,send)
    local ids=Selection.windowIds(self)
    if not ids then return end
    if not current then
        local recent=self:resume()
        if not Position.supported(recent) then return end
        current=recent.id
    end
    if self.db:one("SELECT 1 FROM ("..ids..") WHERE id=?",current) then return end
    -- Upload checks already fetch this document, including its position.
    if self.db:one([[SELECT 1 FROM changes WHERE id=? AND
        (field='reading_progress' OR (?=1 AND state IN ('queued','sending')))]],current,send and 1 or 0) then return end
    return current
end

function Catalog:indexStatus()
    return self.db:one([[SELECT count(*) AS total,count(text_row) AS done FROM files
        WHERE state='ready' AND kind='html']])
end
function Catalog:managed(path)
    if not path then return end
    return self.db:one("SELECT id,kind FROM files WHERE path=? AND state='ready'",path)
end
function Catalog:nextReady(view,id,available)
    -- Rank only downloaded candidates plus the anchor. Never walk one
    -- library page at a time through thousands of online-only articles.
    local clause,args,order=Selection.matching(self,view)
    -- Mixed download lists can contain Feed items. Keep the current article
    -- as an anchor, but never auto-open an action-only item.
    local ready="f.state='ready'"
    if self.config.library.feed_mode=="triage" then ready=ready.." AND coalesce(d.location,'')!='feed'" end
    local sql="WITH ranked AS (SELECT d.id,f.path,row_number() OVER (ORDER BY "..order..") AS pos"..
        clause.." AND (("..ready..[[) OR d.id=?))
        SELECT id,path FROM ranked WHERE pos>(SELECT pos FROM ranked WHERE id=?)
        ORDER BY pos LIMIT 32]]
    repeat
        args[#args+1]=id
        args[#args+1]=id
        local candidates=self.db:query(sql,unpack(args))
        args[#args]=nil
        args[#args]=nil
        for _,r in ipairs(candidates) do
            if not available or available(r.id) then return r end
        end
        if #candidates<32 then return end
        -- A failed availability check can change the matching set. Keep
        -- the original anchor if the last candidate is no longer ready.
        local tail=candidates[#candidates].id
        if self:detail(tail).state=="ready" then id=tail end
    until false
end

function Catalog:hasFTS()
    if self.fts==nil then
        local ok,mod=pcall(self.db.one,self.db,"SELECT name FROM pragma_module_list WHERE name='fts5'")
        self.fts=ok and mod~=nil
    end
    return self.fts
end
function Catalog:ensureIndex()
    assert(self:hasFTS())
    self.db:query("CREATE VIRTUAL TABLE IF NOT EXISTS article_index USING fts5(body)")
end

-- Batch history holds IDs and cursors only. A refresh starts a new history
-- once the first replacement batch is complete. Pausing keeps the old list.
function Catalog:expireBatch(section)
    local prev=self:window(section)
    prev.truncated,prev.streams=false,nil
    self.db:transaction(function()
        self:saveState(windowKey(section),prev)
        self.db:query("UPDATE batches SET snapshot=? WHERE slot=?",json.encode(prev),prev.slot)
    end)
end
function Catalog:batchState(section)
    section=section or "library"
    local prev=self:window(section)
    if not prev or not prev.slot or prev.cap~=self.config.library.preview_limit
        or prev.source~=Sources.forSection(self.config.source,section) then return {} end
    local scan=self:scan(section)
    if scan and scan.batch==1 then return {} end
    local cached=self.db:one("SELECT slot FROM batches WHERE section=? AND number=?",section,prev.batch+1)~=nil
    return {previous=prev.batch>1,more=cached or prev.truncated,cached=cached,number=prev.batch}
end
function Catalog:stepBatch(direction,section)
    section=section or "library"
    local state=self:batchState(section)
    if not (direction==-1 and state.previous or direction==1 and state.cached) then return false end
    local batch=self.db:one("SELECT snapshot FROM batches WHERE section=? AND number=?",section,state.number+direction)
    self:saveState(windowKey(section),json.decode(batch.snapshot))
    return true
end
function Catalog:beginWindow(cap,source,advance,section)
    if advance and not self:batchState(section).more then return end
    local slot=(self:state("preview_slot") or 0)+1
    local scan={section=section,slot=slot,cap=cap,source=source,count=0,fresh=true,batch=1}
    if advance then
        local prev=self:window(section)
        scan.streams,scan.turn=prev.streams,prev.turn
        scan.batch=prev.batch+1
    else
        scan.streams=Sources.streams(source)
    end
    return scan
end

function Catalog:clearBatches(section)
    self.db:query("DELETE FROM library_window WHERE slot IN (SELECT slot FROM batches WHERE section=?)",section)
    self.db:query("DELETE FROM batches WHERE section=?",section)
    self:saveState(windowKey(section),nil)
end

-- Keep only unique library documents, with one shared limit across locations.
-- Checkpoint every cursor in the same transaction as the rows it produced.
function Catalog:ingestWindow(rows,scan,stream,quota,nextPage)
    self.db:transaction(function()
        if scan.fresh then
            -- Reserve a distinct slot even when the first page contains no articles.
            self:saveState("preview_slot",scan.slot)
            scan.fresh=nil
        end
        local skip=stream.skip or 0
        stream.skip=nil
        local target=scan.count+quota
        for i=skip+1,#rows do
            local raw=rows[i]
            if raw.category=="highlight" or raw.category=="note" or str(raw.parent_id) then
                self:upsert(raw)
            elseif stream.location and raw.location==stream.location or not stream.location and raw.location~="feed" then
                if not self.db:one("SELECT 1 FROM library_window WHERE slot=? AND id=?",scan.slot,raw.id) then
                    scan.count=scan.count+1
                    self.db:query("INSERT INTO library_window VALUES(?,?,?)",scan.slot,scan.count,raw.id)
                end
                self:upsert(raw)
                if scan.count>=target then
                    -- Replay the same cursor when Reader overfills a page.
                    if i<#rows then stream.skip=i end
                    break
                end
            end
        end
        if not stream.skip then
            stream.cursor,stream.done=nextPage,not nextPage
            if nextPage then stream.seen[nextPage]=true end
        end
        scan.truncated=Sources.nextPage(scan)~=nil
        scan.complete=scan.count>=scan.cap or not scan.truncated
        if scan.complete then
            for _,s in ipairs(scan.streams) do s.seen=nil end
            if scan.batch==1 then self:clearBatches(scan.section) end
            self.db:query("INSERT INTO batches VALUES(?,?,?,?)",scan.slot,scan.section,scan.batch,json.encode(scan))
        end
        checkpointScan(self,scan)
    end)
end

require("kowise/outbox")(Catalog,str,tagNames)
require("kowise/notebook")(Catalog,str)
return Catalog
