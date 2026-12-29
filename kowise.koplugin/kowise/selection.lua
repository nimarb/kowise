local State=require("kowise/file_state")
local Sources=require("kowise/sources")
local Selection={}
local orders={saved="d.saved",moved="d.moved",opened="coalesce(d.last_local,d.opened)",
    published="d.published",length="d.minutes",progress="coalesce(d.local_progress,d.progress)",
    title="d.title COLLATE NOCASE",author="d.author COLLATE NOCASE",category="d.category"}
-- Use the same position in rows, progress sort and the In progress view.
function Selection.progress(c)
    if not c.config.sync.reading_position then return orders.progress end
    return [[CASE WHEN f.kind IN ('html','epub') AND d.progress>d.local_progress
        THEN d.progress ELSE coalesce(d.local_progress,d.progress) END]]
end
-- SQL fragments below interpolate validated internal integers only. Keep the
-- same ID selection for local browsing, coverage and automatic downloads.
function Selection.windowIds(self)
    local cap=self.config.library.preview_limit
    if cap==0 then return end
    local slots={}
    for _,section in ipairs({"library","feed"}) do
        local window=self:window(section) or self:scan(section)
        if window and window.slot then slots[#slots+1]=("%d"):format(window.slot) end
    end
    if #slots>0 then
        -- A move out of Feed stays visible even after paging past its preview.
        return ([[SELECT id FROM library_window WHERE slot IN (%s) AND position<=%d
            UNION SELECT id FROM changes WHERE field='location' AND base='"feed"']]):format(table.concat(slots,","),cap)
    end
    -- Before the first limited sync, use metadata already available offline.
    return ("SELECT id FROM documents WHERE coalesce(location,'')!='feed' ORDER BY moved DESC,id LIMIT %d"):format(cap)
end

-- Never auto-download the entire Feed in full inventory mode.
function Selection.autoDownloadFeed(config)
    return config.library.feed_mode=="read" and config.library.preview_limit>0 and Sources.selected(config.source).feed
end

local scopeClause={
    manual="0",
    trip="d.id IN (SELECT id FROM trip)",
    active="d.location IN ('new','later','shortlist')",
    library="d.location IN ('new','later','shortlist','archive')",
    shortlist="(d.location='shortlist' OR (d.location IN ('new','later') AND EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name='shortlist')))",
}
function Selection.downloads(scope,c)
    local rule=assert(scopeClause[scope])
    if (scope=="active" or scope=="library") and Selection.autoDownloadFeed(c.config) then
        rule=rule.." OR d.location='feed'"
    end
    if scope~="trip" then rule="("..rule..") AND coalesce(f.state,'')!='removed'" end
    local explicit="f.pinned=1 OR f.priority>0"
    if scope~="trip" and scope~="manual" then
        local ids=Selection.windowIds(c)
        if ids then
            -- Constrain the candidate set before sorting or counting. Pins
            -- and explicitly requested downloads survive a window change.
            return "d.id IN (SELECT id FROM ("..ids..") UNION SELECT id FROM files WHERE pinned=1 OR priority>0)"
                .." AND (("..rule..") OR "..explicit..")"
        end
    end
    return "(("..rule..") OR "..explicit..")"
end

function Selection.limited(view)
    return not (view.preset=="downloads" or view.scope or view.preset=="trip"
        or view.preset=="pinned" or view.preset=="pending" or view.preset=="notebook")
end

function Selection.ascending(view)
    local asc=view.sort=="title" or view.sort=="author" or view.sort=="category" or view.sort=="length"
    if view.reverse then return not asc end
    return asc
end

function Selection.matching(self,view)
    local where,args={},{}
    local function filter(expr,...)
        where[#where+1]=expr
        for _,value in ipairs({...}) do args[#args+1]=value end
    end
    if Selection.limited(view) then
        local ids=Selection.windowIds(self)
        if ids then filter("d.id IN ("..ids..")") end
    end
    if view.scope then
        filter(Selection.downloads(view.scope,self))
    end
    if view.preset=="trip" then
        filter("d.id IN (SELECT id FROM trip)")
    end
    if not view.location or view.location=="all" then
        if not view.scope and view.preset~="trip" and view.preset~="downloads" then
            filter("coalesce(d.location,'')!='feed'")
        end
    else filter("d.location=?",view.location) end
    if view.preset=="missing" then filter("coalesce(f.state,'idle')!='ready'")
    elseif view.preset=="partial" then filter("f.state='ready' AND f.media>0")
    elseif view.preset=="failed" then filter(State.problem)
    elseif view.preset=="shortlist" then
        filter("d.location IN ('new','later') AND EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name='shortlist')")
    elseif view.preset=="continue" then
        local fraction=Selection.progress(self)
        filter("d.location!='archive' AND ("..fraction..")>0 AND ("..fraction..")<1")
    elseif view.preset=="quick" then filter("d.minutes<10 AND d.location!='archive'")
    elseif view.preset=="long" then filter("d.minutes>30 AND d.location!='archive'")
    elseif view.preset=="recent" then filter("d.saved>=? AND d.location!='archive'",os.time()-604800)
    elseif view.preset=="pending" then filter("EXISTS(SELECT 1 FROM changes WHERE id=d.id)")
    elseif view.preset=="pinned" then filter("f.pinned=1")
    elseif view.preset=="notebook" then filter("EXISTS(SELECT 1 FROM notebook WHERE parent=d.id)") end
    if view.ready or view.preset=="downloads" then filter("f.state='ready'") end
    if view.category then filter("d.category=?",view.category) end
    if view.tag then filter("EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name=?)",view.tag) end
    if view.query and view.query~="" then
        if view.within=="notes" then
            filter([[ (instr(lower(coalesce(d.notes,'')),lower(?))>0 OR EXISTS(SELECT 1 FROM notebook n
                LEFT JOIN child_notes x ON x.parent=n.external_id WHERE n.parent=d.id
                AND instr(lower(coalesce(n.passage,'')||' '||coalesce(n.note,'')||' '||coalesce(x.content,'')),lower(?))>0)) ]],
                view.query,view.query)
        elseif view.within=="text" then
            if self.config.library.index_article_text and self:hasFTS() then
                local phrase='"'..view.query:gsub('"','""')..'"'
                filter("f.state='ready' AND f.text_row IN (SELECT rowid FROM article_index WHERE article_index MATCH ?)",phrase)
            else filter("0") end
        else
            filter([[instr(lower(d.title||' '||coalesce(d.author,'')||' '||coalesce(d.site,'')||' '||d.tags),lower(?))>0]],view.query)
        end
    end
    local clause=" FROM documents d LEFT JOIN files f ON f.id=d.id WHERE "..table.concat(where," AND ")
    local key=view.sort=="progress" and Selection.progress(self) or orders[view.sort] or orders.moved
    local order=key..(Selection.ascending(view) and " ASC" or " DESC").." NULLS LAST,d.id"
    return clause,args,order
end
return Selection
