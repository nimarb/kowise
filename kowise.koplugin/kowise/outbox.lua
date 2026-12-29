local json=require("dkjson")

return function(Catalog,str,tagNames)
    local destinations={new=true,later=true,archive=true}
    local function pendingChange(self,id,field)
        return self.db:one("SELECT * FROM changes WHERE id=? AND field=?",id,field)
    end

    -- All individual and batch actions share the same journal. A group is
    -- committed once and has one Undo. Never undo only part of a conflicted group.
    local function put(self,d,field,value,pending)
        local base=pending and pending.base or json.encode(d.remote[field])
        if field=="seen" and not pending then base=json.encode(d.seen) end
        local wanted=json.encode(value)
        if wanted==base then
            self.db:query("DELETE FROM changes WHERE id=? AND field=?",d.id,field)
        else
            self.db:query([[INSERT OR REPLACE INTO changes(id,field,base,wanted,state,at)
                VALUES(?,?,?,?,'queued',?)]],d.id,field,base,wanted,os.time())
        end
        self:project(d.id)
        return {id=d.id,field=field,previous=d[field],wanted=wanted}
    end

    function Catalog:edit(id,field,value,original)
        assert((field=="location" and destinations[value]) or (field=="notes" and type(value)=="string")
            or (field=="seen" and type(value)=="boolean")
            or (field=="tags" and type(value)=="table"),"unsupported change")
        return self.db:transaction(function()
            local d=assert(self:detail(id))
            local pending=pendingChange(self,id,field)
            if pending and pending.state~="queued" then return false end
            if field=="tags" then value=assert(tagNames(value)) end
            -- The editor may have stayed open through a metadata refresh. Keep
            -- the value the user saw as the base for conflict detection.
            if original and original[field]~=d[field] and value~=d[field] and field~="tags" then
                local base=json.encode(original[field])
                self.db:query([[INSERT OR REPLACE INTO changes(id,field,base,wanted,state,at,reason,observed)
                    VALUES(?,?,?,?,'review',?,?,?)]],id,field,base,json.encode(value),os.time(),
                    "Changed while editing",json.encode(d.remote[field]))
                self:project(id)
                self:saveState("undo",nil)
                return false
            end
            self:saveState("undo",{put(self,d,field,value,pending)})
            return true
        end)
    end

    local function withTag(tags,name)
        local result={name}
        for _,tag in ipairs(tags) do result[#result+1]=tag end
        return tagNames(result)
    end

    function Catalog:editMany(ids,field,value)
        assert(#ids<=100 and (field=="location" and destinations[value] or field=="tags" and str(value)))
        local group,skipped={},{}
        self.db:transaction(function()
            for _,id in ipairs(ids) do
                local d=self:detail(id)
                local pending=pendingChange(self,id,field)
                if not d or pending and pending.state~="queued" then
                    skipped[#skipped+1]=(d and d.title or id).." · unavailable or awaiting review"
                else
                    local wanted=field=="tags" and withTag(d.tags,value) or value
                    if json.encode(d[field])==json.encode(wanted) then
                        skipped[#skipped+1]=d.title.." · already set"
                    else
                        group[#group+1]=put(self,d,field,wanted,pending)
                    end
                end
            end
            if #group>0 then self:saveState("undo",group) end
        end)
        return #group,skipped
    end

    function Catalog:undo()
        local undo=self:state("undo")
        if not undo then return false end
        return self.db:transaction(function()
            local actions={}
            self:saveState("undo",nil)
            for _,op in ipairs(undo) do
                local d=self:detail(op.id)
                local pending=pendingChange(self,op.id,op.field)
                if not d or json.encode(d[op.field])~=op.wanted or pending and pending.state~="queued" then return false end
                local cancel=pending and (pending.base==json.encode(op.previous) or pending.base=="null")
                if not cancel and (op.previous==nil or op.field=="location" and not destinations[op.previous]) then return false end
                actions[#actions+1]={op=op,doc=d,pending=pending,cancel=cancel}
            end
            for _,a in ipairs(actions) do
                local op=a.op
                if a.cancel then
                    self.db:query("DELETE FROM changes WHERE id=? AND field=?",op.id,op.field)
                    self:project(op.id)
                else
                    put(self,a.doc,op.field,op.previous,a.pending)
                end
            end
            return true
        end)
    end

    function Catalog:finish(id)
        local reading=self.config.reading
        local tag=reading.finish_tag
        if not reading.auto_archive and tag=="" then return end
        local d=self:detail(id)
        if not d then return end
        return self.db:transaction(function()
            local group={}
            local active=d.location=="new" or d.location=="later" or d.location=="shortlist" or d.location=="feed"
            if reading.auto_archive and active and not pendingChange(self,id,"location") then
                group[1]=put(self,d,"location","archive")
            end
            local blocked=false
            if tag~="" then
                local tags=withTag(d.tags,tag)
                if #tags>#d.tags then
                    local pending=pendingChange(self,id,"tags")
                    blocked=pending and pending.state~="queued"
                    if not blocked then group[#group+1]=put(self,d,"tags",tags,pending) end
                end
            end
            if #group>0 then self:saveState("undo",group) end
            return not blocked
        end)
    end

    -- Local drafts remain visible in the activity list. Only actionable work
    -- contributes to the badge, even when individual upload switches are off.
    function Catalog:status()
        local sync=self.config.sync
        local r=self.db:one([[SELECT
            (SELECT count(*) FROM changes) AS edits,
            (SELECT count(*) FROM notebook WHERE status IN ('queued','note','review','sending')) AS highlights,
            (SELECT count(*) FROM changes WHERE state IN ('review','sending'))+
            (SELECT count(*) FROM notebook WHERE status IN ('review','sending')) AS review,
            (SELECT count(*) FROM changes WHERE state='queued' AND CASE WHEN field='reading_progress' THEN ? ELSE ? END)
            +(SELECT count(*) FROM notebook WHERE status IN ('queued','note') AND ?) AS waiting,
            EXISTS(SELECT 1 FROM documents) AS has_docs]],
            sync.reading_position and 1 or 0,sync.upload_edits and 1 or 0,sync.upload_highlights and 1 or 0)
        r.pending=r.waiting+r.review
        r.localOnly=r.edits+r.highlights-r.pending
        return r
    end
    function Catalog:changeLabel(op)
        local state=op.state or op.status
        if state=="review" or state=="sending" then return "Needs review" end
        local key=not op.field and "upload_highlights" or op.field=="reading_progress" and "reading_position" or "upload_edits"
        return self.config.sync[key] and "Waiting to upload" or "Local only"
    end

    function Catalog:reviewPage(page,size)
        local status=self:status()
        local total=status.edits+status.highlights
        local pages=math.max(1,math.ceil(total/size))
        page=math.min(pages,page)
        local offset=(page-1)*size
        local rows={}
        if offset<status.edits then
            rows=self.db:query([[SELECT c.*,d.title FROM changes c JOIN documents d ON c.id=d.id
                ORDER BY c.at,c.id,c.field LIMIT ? OFFSET ?]],size,offset)
        end
        if #rows<size then
            for _,n in ipairs(self.db:query([[SELECT key,parent,passage,status,note,has_anchor FROM notebook
                WHERE status IN ('queued','sending','note','review') ORDER BY changed DESC,key LIMIT ? OFFSET ?]],
                size-#rows,math.max(0,offset-status.edits))) do rows[#rows+1]=n end
        end
        return rows,page,pages
    end
    function Catalog:pendingEdits(send,progress,limit)
        return self.db:query([[SELECT * FROM changes WHERE state IN ('queued','sending')
            AND ((field='reading_progress' AND ?=1) OR (field!='reading_progress' AND ?=1))
            ORDER BY at,id,field LIMIT ?]],progress and 1 or 0,send and 1 or 0,limit)
    end

    -- Network reads yield to the library. A user can undo or replace a queued
    -- edit before the response comes back. Never upload that stale snapshot.
    function Catalog:matchesChange(op)
        local row=pendingChange(self,op.id,op.field)
        return row and row.state==op.state and row.wanted==op.wanted and row.base==op.base
    end

    function Catalog:confirmChange(op,value)
        if op.field=="reading_progress" then
            -- A later page turn can arrive during PATCH or its readback.
            self.db:query([[UPDATE changes SET base=?,state='queued',sent=NULL,observed=NULL,reason=NULL
                WHERE id=? AND field='reading_progress' AND cast(wanted AS REAL)>?]],
                json.encode(value),op.id,value+0.000001)
            if self.db:one("SELECT changes() AS n").n>0 then return end
        end
        self:setChange(op,nil)
    end

    function Catalog:unsent(op)
        self.db:query([[UPDATE changes SET state='queued',sent=NULL,observed=NULL,reason=NULL
            WHERE id=? AND field=? AND state='sending']],op.id,op.field)
    end

    function Catalog:setChange(op,state,reason,observed,sent)
        self.db:transaction(function()
            if state then
                if state=="review" then
                    for _,edit in ipairs(self:state("undo") or {}) do
                        if edit.id==op.id and edit.field==op.field then
                            self:saveState("undo",nil)
                            break
                        end
                    end
                end
                self.db:query([[UPDATE changes SET state=?,reason=?,observed=?,sent=coalesce(?,sent)
                    WHERE id=? AND field=?]],state,reason,observed,sent,op.id,op.field)
            else
                self.db:query("DELETE FROM changes WHERE id=? AND field=?",op.id,op.field)
            end
            self:project(op.id)
        end)
    end

    function Catalog:resolve(id,field,keep)
        local op=assert(self.db:one("SELECT * FROM changes WHERE id=? AND field=? AND state='review'",id,field))
        if keep then
            local current=assert(self:detail(id)).remote[field]
            assert(current~=nil and json.encode(current)==op.observed,"refresh and review the current value")
            self.db:query([[UPDATE changes SET base=?,state='queued',sent=NULL,reason=NULL
                WHERE id=? AND field=?]],op.observed,id,field)
        else
            self:setChange(op,nil)
        end
    end
end
