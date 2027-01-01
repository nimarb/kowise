local json=require("dkjson")
local Position=require("kowise/position")

return function(Catalog,str)
    function Catalog:hasOtherMark(entry)
        return self.db:one([[SELECT key FROM notebook WHERE parent=? AND passage=? AND key!=?
            AND status!='remote' LIMIT 1]],entry.parent,entry.passage,entry.key)~=nil
    end
    function Catalog:pendingMarks()
        -- An interrupted create might already have reached Reader.
        self.db:query("UPDATE notebook SET status='review' WHERE status='sending'")
        return self.db:query([[SELECT key FROM notebook WHERE status IN ('queued','note')
            ORDER BY changed,key]])
    end
    function Catalog:pendingMark(key)
        return self.db:one("SELECT * FROM notebook WHERE key=? AND status IN ('queued','note')",key)
    end
    local function anchor(pos)
        if type(pos)~="table" then return tostring(pos) end
        return table.concat({tostring(pos.page),tostring(pos.x),tostring(pos.y)},":")
    end
    local function markKey(id,path,mark)
        return require("ffi/sha2").sha256(json.encode({id,path,mark.datetime or "",anchor(mark.pos0),anchor(mark.pos1)}))
    end

    -- Use live KOReader annotations as the authority, never a remote text offset.
    function Catalog:target(id,path,entry,marks)
        local file=self:managed(path)
        if not file or file.id~=id or entry.parent~=id then return end
        local target
        for _,mark in ipairs(marks or {}) do
            if mark.drawer and mark.pos0 and entry.key==markKey(id,path,mark) then
                if target or mark.text~=entry.passage then return end
                local page=mark.page or (type(mark.pos0)=="table" and mark.pos0.page or mark.pos0)
                if type(page)~="number" and type(page)~="string" then return end
                target={page=page,pos=mark.pos0}
            end
        end
        return target
    end

    function Catalog:capture(path,marks,progress,baseline)
        local file=self:managed(path)
        if not file then return end
        self.db:transaction(function()
            local now=os.time()
            if not Position.valid(progress) then progress=nil end
            self.db:query("UPDATE documents SET last_local=?,local_progress=coalesce(?,local_progress) WHERE id=?",
                now,progress,file.id)
            -- Opening, restoring a rounded page and following a highlight are
            -- navigation. Only a subsequent advance may produce an upload.
            if progress and progress>(baseline or 0)+0.000001 and Position.supported(file) and self.config.sync.reading_position then
                local base=self:detail(file.id).remote.reading_progress
                if Position.valid(base) and progress>base+0.000001 then
                    self.db:query([[INSERT INTO changes(id,field,base,wanted,state,at)
                        VALUES(?,'reading_progress',?,?,'queued',?)
                        ON CONFLICT(id,field) DO UPDATE SET wanted=excluded.wanted,at=excluded.at
                        WHERE changes.state IN ('queued','sending') AND cast(changes.wanted AS REAL)<cast(excluded.wanted AS REAL)]],
                        file.id,json.encode(base),json.encode(progress),now)
                end
            end
            -- KOReader also has page bookmarks that never become notebook entries.
            -- Only an observed empty list makes this exact copy safe to rotate.
            self:saveState("annotations:"..path,marks and #marks>0)
            if not marks then return end
            local seen={}
            for _,mark in ipairs(marks) do
                if mark.drawer and str(mark.text) then
                    local key=markKey(file.id,path,mark)
                    local old=self.db:one("SELECT * FROM notebook WHERE key=?",key)
                    local note=str(mark.note) or ""
                    local status=old and old.status or "queued"
                    if not mark.pos0 or mark.text_edited then status="local"
                    elseif seen[key] or old and old.passage~=mark.text then status="review"
                    elseif old and old.status=="sent" and old.note~=note then status="note" end
                    self.db:query([[INSERT INTO notebook(key,parent,passage,note,status,changed,has_anchor) VALUES(?,?,?,?,?,?,?)
                        ON CONFLICT(key) DO UPDATE SET passage=excluded.passage,note=excluded.note,
                        status=excluded.status,changed=excluded.changed,has_anchor=excluded.has_anchor
                        WHERE notebook.status!=excluded.status
                        OR notebook.note IS NOT excluded.note OR notebook.passage IS NOT excluded.passage
                        OR notebook.has_anchor!=excluded.has_anchor]],key,file.id,mark.text,note,status,now,mark.pos0 and 1 or 0)
                    seen[key]=true
                end
            end
            for _,entry in ipairs(self.db:query([[SELECT key,status FROM notebook WHERE parent=?
                AND status!='remote' AND has_anchor=1]],file.id)) do
                if not seen[entry.key] then
                    self.db:query([[UPDATE notebook SET has_anchor=0,
                        status=CASE WHEN status IN ('queued','note','sending') THEN 'local' ELSE status END
                        WHERE key=?]],entry.key)
                end
            end
        end)
    end
    function Catalog:entries(id,page,size)
        local where=[[ FROM notebook WHERE parent=? AND (status!='remote' OR NOT EXISTS
            (SELECT 1 FROM notebook n WHERE n.external_id=notebook.external_id AND n.status!='remote'))]]
        local count=self.db:one("SELECT count(*) AS n"..where,id).n
        local pages=math.max(1,math.ceil(count/size))
        page=math.min(pages,page)
        local rows=self.db:query([[SELECT notebook.*,(SELECT group_concat(content,char(10)) FROM child_notes
            WHERE parent=notebook.external_id) AS attached]]..where..
            " ORDER BY changed DESC,key LIMIT ? OFFSET ?",id,size,(page-1)*size)
        for _,row in ipairs(rows) do
            if row.attached and row.attached~=row.note then
                row.note=str(row.note) and row.note.."\n"..row.attached or row.attached
            end
        end
        return rows,page,pages
    end
    function Catalog:matchesMark(entry,sending)
        local row=self.db:one("SELECT passage,note,status FROM notebook WHERE key=?",entry.key)
        return row and (row.status=="queued" or row.status=="note" or sending and row.status=="sending")
            and row.passage==entry.passage and row.note==entry.note
    end
    function Catalog:markStatus(key,status,external,note)
        -- If the local note changed during PATCH keep it queued against the
        -- verified server note. Never resurrect a user's Keep local decision.
        self.db:query([[UPDATE notebook SET status=CASE
            WHEN status='local' OR ?='local' THEN 'local'
            WHEN status='review' THEN 'review'
            WHEN ?='sent' AND note IS NOT ? THEN 'note'
            ELSE ? END,external_id=coalesce(?,external_id),
            sent_note=coalesce(?,sent_note) WHERE key=?]],status,status,note,status,external,note,key)
    end
end
