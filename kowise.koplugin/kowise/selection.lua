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

local recent={key="recent_count",where="d.location!='archive'",order="d.saved DESC,d.id"}
local archived={key="archived_count",where="d.location='archive'",order="d.moved DESC,d.saved DESC,d.id"}
Selection.groups={recent,archived}

local function recentSources(scope,config)
    if scope=="shortlist" then
        return [[(d.location='shortlist' OR (d.location IN ('new','later') AND
            EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name='shortlist')))]]
    end
    if Selection.autoDownloadFeed(config) then return "d.location IN ('new','later','shortlist','feed')" end
    return "d.location IN ('new','later','shortlist')"
end

-- Rank existing copies alongside eligible previews so browsing an older
-- batch cannot replace newer copies or cause repeated downloads.
local function selectedIds(group,config,source,window)
    if window then source=source.." AND d.id IN ("..window..")" end
    local candidates="SELECT d.id FROM documents d WHERE "..source
    local count=config.downloads[group.key]
    if count==0 then return candidates end
    local ranked=[[SELECT d.id FROM documents d LEFT JOIN files f ON f.id=d.id
        WHERE d.id IN (]]..candidates..[[ UNION SELECT id FROM files WHERE state='ready')
        AND ]]..group.where..[[ AND coalesce(f.pinned,0)=0 AND coalesce(f.state,'')!='removed'
        ORDER BY ]]..group.order.." LIMIT "..count
    return candidates.." AND d.id IN ("..ranked..")"
end

function Selection.downloads(scope,c)
    local ids={"SELECT id FROM files WHERE pinned=1 OR priority>0"}
    if scope~="manual" then
        local window=Selection.windowIds(c)
        local source=recentSources(scope,c.config)
        ids[#ids+1]=selectedIds(recent,c.config,source,window)
        if scope=="library" then
            ids[#ids+1]=selectedIds(archived,c.config,archived.where,window)
        end
    end
    return "d.id IN ("..table.concat(ids," UNION ")..") AND coalesce(f.state,'')!='removed'"
end

local function usesWindow(view)
    return not (view.ready or view.preset=="downloads" or view.scope
        or view.preset=="pinned" or view.preset=="pending" or view.preset=="notebook")
end

local function includeDownloads(view)
    return view.preset=="continue" or view.query and view.query:find("%S")
end

-- Only ordinary preview lists can turn the page into another batch.
function Selection.limited(view)
    return usesWindow(view) and not includeDownloads(view)
end

function Selection.ascending(view)
    local asc=view.sort=="title" or view.sort=="author" or view.sort=="category" or view.sort=="length"
    if view.reverse then return not asc end
    return asc
end

local activeReads={continue=true,quick=true,long=true,recent=true}

function Selection.matching(self,view)
    local where,args={},{}
    local function filter(expr,...)
        where[#where+1]=expr
        for _,value in ipairs({...}) do args[#args+1]=value end
    end
    if usesWindow(view) then
        local ids=Selection.windowIds(self)
        if ids and includeDownloads(view) then
            -- Keep the initial preview's ORDER BY and LIMIT inside the union.
            ids="SELECT id FROM ("..ids..") UNION SELECT id FROM files WHERE state='ready'"
        end
        if ids then filter("d.id IN ("..ids..")") end
    end
    if view.scope then
        filter(Selection.downloads(view.scope,self))
    end
    if not view.location or view.location=="all" then
        if not view.scope and view.preset~="downloads" then
            filter("coalesce(d.location,'')!='feed'")
        end
        if activeReads[view.preset] then filter("d.location!='archive'") end
    else filter("d.location=?",view.location) end
    if view.preset=="missing" then filter("coalesce(f.state,'idle')!='ready'")
    elseif view.preset=="partial" then filter("f.state='ready' AND f.media>0")
    elseif view.preset=="failed" then filter(State.problem)
    elseif view.preset=="shortlist" then
        filter("d.location IN ('new','later') AND EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name='shortlist')")
    elseif view.preset=="continue" then
        local fraction=Selection.progress(self)
        filter("("..fraction..")>0 AND ("..fraction..")<1")
    elseif view.preset=="quick" then filter("d.minutes<10")
    elseif view.preset=="long" then filter("d.minutes>30")
    elseif view.preset=="recent" then filter("d.saved>=?",os.time()-604800)
    elseif view.preset=="pending" then filter("EXISTS(SELECT 1 FROM changes WHERE id=d.id)")
    elseif view.preset=="pinned" then filter("f.pinned=1")
    elseif view.preset=="notebook" then filter("EXISTS(SELECT 1 FROM notebook WHERE parent=d.id)") end
    if view.ready or view.preset=="downloads" then filter("f.state='ready'") end
    if view.category then filter("d.category=?",view.category) end
    if view.tag then filter("EXISTS(SELECT 1 FROM labels WHERE document=d.id AND name=?)",view.tag) end
    if view.query and view.query:find("%S") then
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
