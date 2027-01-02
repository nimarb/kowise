local State=require("kowise/file_state")
local Sources=require("kowise/sources")
local Panel=require("kowise/screen")
local Actions=require("kowise/actions")
local Selection=require("kowise/selection")
local Time=require("kowise/time")
local UI=require("ui/uimanager")
local Browser=Panel:extend{}
local Options=require("kowise/options")
local Settings=require("kowise/settings")
local sorts=Options.sorts
local locations=Options.locations
local filters={
    {"downloads","Downloaded","Copies available offline","moved"},
    {"shortlist","Shortlist","Tagged shortlist in Inbox or Later","saved"},
    {"continue","In progress","Partly read articles","opened"},
    {"quick","Quick reads","Under 10 minutes","length"},
    {"recent","Recent","Saved this week","saved"},
    {"long","Long reads","Over 30 minutes","saved"},
    {"pinned","Pinned","Pinned for offline reading","saved"},
    {"notebook","Notebook","Articles with highlights","opened"},
    {"pending","Changes","Moves, tags and notes","moved"},
}
local presets={}
for _,item in ipairs(filters) do presets[item[1]]=item[2] end

local function sourceText(key)
    if key==Sources.all then return "All locations + Feed" end
    if not key then return "All locations" end
    return (key:gsub("[^,]+",locations):gsub(","," + "))
end

local function button(text,tap,width,bold,font)
    return {text=text,tap=tap,width=width,bold=bold,font=font}
end
local function rightButton(text,tap,bold,font)
    return {text=text,tap=tap,bold=bold,font=font,right=true}
end
local function row(title,sub,tap,hold)
    return {title=title,sub=sub,tap=tap,hold=hold}
end
local function checkbox(enabled,title,sub,tap)
    return {title=title,sub=sub,tap=tap,checked=enabled==true}
end
local function pct(d)
    if d.fraction and d.fraction>0 then return math.floor(d.fraction*100+0.5).."%" end
end
local function allDownloads(v)
    return v.preset=="downloads" and (not v.location or v.location=="all")
        and not v.category and not v.tag and not v.scope
end
local function matchCount(n)
    return n..(n==1 and " match" or " matches")
end
function Browser:init()
    self:configure()
    self:restoreTab(self.catalog:state("view"))
    self.mode=self.readerTags and "tags" or "library"
    self.selected=self.readerTags
    self.stack={}
    self.sheet_page=1
    self.compact=self.catalog.config.library.compact
    self.large=self.catalog.config.library.large_text
    self:rebuild()
end
function Browser:invoke(action)
    if self.closed then return end
    local ok=pcall(action)
    if not ok then
        self.host:notice("Kowise could not complete that action. Check storage and pending changes.")
    end
end
function Browser:push(mode,id)
    self.pendingRead=nil
    if mode=="tags" then self.tagQuery=nil end
    self.stack[#self.stack+1]={self.mode,self.selected,self.sheet_page}
    self.mode,self.selected,self.sheet_page=mode,id,1
    self:rebuild()
end
function Browser:home()
    self.pendingRead=nil
    self.picks=nil
    self.readerTags=nil
    self.stack={}
    self.mode="library"
    self:rebuild()
end
function Browser:onBack()
    self:closeTagSearch()
    if self.readerTags and #self.stack==0 then UI:close(self) return true end
    if self.mode=="library" then self.picks=nil end
    local prior=table.remove(self.stack)
    if prior then
        self.mode,self.selected,self.sheet_page=unpack(prior,1,3)
        self:rebuild()
    elseif self.view.previousSearch then
        self.view=self.view.previousSearch
        self:home()
    else
        self.catalog:saveState("view",self.view)
        UI:close(self)
    end
    return true
end
function Browser:batchState()
    if self.picks or not Selection.limited(self.view) or self.host.transfer or self.catalog:state("paused_job") then return {} end
    return self.catalog:batchState(Sources.section(self.view.location))
end
function Browser:stepBatch(direction)
    local batch=self:batchState()
    if not batch.number then return end
    if direction==1 and batch.more and not batch.cached then
        self.host:start(self,"load_next")
        return
    end
    if self.catalog:stepBatch(direction,Sources.section(self.view.location)) then
        -- Catalog:page clamps to the last page of the preceding batch.
        self.view.page,self.view.anchor=direction==-1 and math.huge or 1,nil
        self:home()
    end
end
function Browser:turn(delta)
    local p=self.model
    local target=p.page+delta
    if target>=1 and target<=p.pages then
        if self.mode=="library" then
            self.pendingRead=nil
            self.view.page,self.view.anchor=target,nil
        else self.sheet_page=target end
        self:rebuild()
    elseif self.mode=="library" and (delta==1 or delta==-1) then
        self:stepBatch(delta)
    end
end
function Browser:setView(view)
    self:applyOrder(view)
    self:home()
end
function Browser:applyOrder(view)
    local saved=self.catalog.config.library.sort_orders
    view.sort=view.sort or ((view.category or view.tag or view.location=="feed") and "saved" or "moved")
    local tab=self:currentTab(view)
    view.tab=tab and tab.name
    view.tabAnchors=self.tabAnchors
    local pref=saved[self:key(view)]
    if self:matchesTab(view,tab) and tab.sort then pref=tab end
    if type(pref)=="table" and sorts[pref.sort] then view.sort,view.reverse=pref.sort,pref.reverse==true end
    self.view=view
end
function Browser:key(v)
    local name=v.location=="new" and "inbox" or v.location or "all"
    if not (v.preset or v.category or v.tag) then return name end
    return table.concat({name,v.preset or "",v.category or "",v.tag or ""},"/")
end
function Browser:move(d,location)
    if not self.catalog:edit(d.id,"location",location,d) then
        self.host:notice("A move is being sent or needs review. Open Sync details → Unsynced Changes.")
        return
    end
    self:rebuild()
end
function Browser:open(id,entry)
    local path,reason=self.files:readable(id,true)
    if not path then self.host:notice(reason) self:rebuild() return end
    self.view.anchor=id
    self.catalog:saveState("view",self.view)
    self.host:open(path,self,entry)
end

function Browser:tapArticle(d)
    local feed=d.location=="feed"
    if feed and self.catalog.config.library.feed_mode=="triage" then return self:push("detail",d.id) end
    if State.canOpen(d) then return self:open(d.id) end
    if not feed or not State.canQueue(d) or not self:canDownloadNow() then return self:push("detail",d.id) end

    -- Navigation cancels opening. The transfer bar can repaginate the list by itself.
    self.pendingRead=d.id
    self:requestDownload(d,function()
        if self.pendingRead~=d.id then return end
        self.pendingRead=nil
        self:open(d.id)
    end)
end

function Browser:resumeCandidate()
    if not self.catalog.config.library.continue_reading or self.view.ready or self.view.preset or self.view.query or self.view.category or self.view.tag or self.picks
        or self.view.location=="archive" or self.view.scope then return end
    return self.catalog:resume()
end

function Browser:loadLocation(loc)
    if self.host.transfer or self.catalog:state("paused_job") then
        self.host:notice("Finish or discard the current transfer before changing sources.")
        return
    end
    local selected=Sources.selected(self.catalog.config.source)
    selected[loc]=true
    self.host:confirm("Include "..locations[loc].." in Load from and refresh previews? Existing downloads and edits stay here.",function()
        self.catalog.config:set("library","locations",Sources.list(selected))
        self:setView({location=loc})
        self.host:start(self,"source")
    end)
end

function Browser:library()
    local v=self.view
    if v.size and v.size~=self.capacity and not v.anchor then
        -- A page number alone points at different articles after reflow.
        local old=self.model and self.model.rows[1]
        if old and old.article then v.anchor=old.id end
    end
    v.size=self.capacity
    local page=self.catalog:page(v)
    v.page=page.page
    v.anchor=nil
    self.firstArticle=page.rows[1] and page.rows[1].id
    local m={page=page.page,pages=page.pages,rows={},tabs={}}
    local libraryStatus=self.catalog:status()
    m.header={button("Menu",function()self:push("actions")end,.30),
        button("KOWise",function()self:push("settings")end,.40,true,24),
        {text=self.host.transfer and "Syncing" or self.catalog:state("paused_job") and "Resume" or "Sync",
            width=.19,bold=true,tap=function()self:quickSync()end,hold=function()self:push("sync")end},
        rightButton(v.previousSearch and "‹" or "×",function()self:onBack()end,false,27)}
    for i,tab in ipairs(self.catalog.config.library.tabs) do
        local b=button(tab.name,function()self:selectTab(tab)end)
        b.hold=function()self:push("editTab",i)end
        b.active=tab.name==v.tab
        if b.active and self:matchesTab(v,tab) then
            -- Temporary results must not replace the tab's reading position.
            self.tabAnchors[tab.name]=self.firstArticle
        end
        m.tabs[i]=b
    end
    local resume=self.resumeDoc
    if resume then
        local progress=pct(resume)
        local label=progress and "Continue reading ("..progress..")" or "Continue reading"
        m.resume={button(label..": "..resume.title,
            function()self:open(resume.id)end,nil,true)}
    end
    local label=v.query or (v.tag and "#"..v.tag) or v.category
        or presets[v.preset] or (v.ready and "Downloaded")
    if not label and not v.tab then label=locations[v.location] end
    if not label or label==v.tab then label="Filter" end
    local ascending=Selection.ascending(v)
    m.tools={button(label,function()self:push("filter")end),
        button((sorts[v.sort] or "Moved")..(ascending and " ↑" or " ↓"),function()self:push("sort")end),
        button(v.within=="notes" and "Notes" or v.within=="text" and "Text" or "Search",function()self:search()end)}
    if self.picks then
        m.header={button("Cancel",function()self:onBack()end,.25),
            button(#self.picks.." selected",function()Actions.reviewSelection(self)end,.50,true),
            button("Review",function()Actions.reviewSelection(self)end,nil,true)}
        m.tabs={button("Select page",function()Actions.pickPage(self,page.rows)end),
            button("Clear selection",function()self.picks={} self:rebuild()end)}
        m.tools=nil
    elseif v.query then
        local matches=matchCount(page.count)
        m.summary=allDownloads(v) and "All downloads · "..matches or matches.." / "..page.offline.." downloaded"
    else
        m.more=self:batchState().more
        m.summary=("%d %s / %d DL'd / %d pending"):format(
            page.count,page.count==1 and "article" or "articles",page.offline,libraryStatus.pending)
    end
    for _,d in ipairs(page.rows) do
        local minutes=d.minutes and d.minutes.." min" or d.category or "Item"
        local source=d.site or d.author or d.category or ""
        local meta=minutes..", saved "..Time.age(d.saved)
        if source~="" then meta=meta..", "..source end
        local status=State.label(d,self.host.transfer)
        if d.pending>0 then status=status..", "..(d.waiting>0 and "pending" or "local") end
        if d.pinned==1 then status="★ "..status end
        local tags=#d.tags>0 and "   #"..table.concat(d.tags,"  #") or ""
        m.rows[#m.rows+1]={article=true,id=d.id,title=d.title,sub=self.compact and status..", "..meta or meta,
            tags=status..tags,percent=pct(d),cover=d.cover,
            tap=function()self:tapArticle(d)end,more=function()self:push("detail",d.id)end}
        if self.picks then
            local r=m.rows[#m.rows]
            r.checked=Actions.isPicked(self,d.id)~=nil
            r.tap=function()Actions.pick(self,d)end
            r.more=r.tap
        end
    end
    if page.count==0 and v.query then
        local offer=self:downloadSearch()
        m.empty="No matches in this view"
        m.hint=offer and offer.title.." · "..offer.sub or "Edit search"
        m.emptyTap=offer and offer.tap or function()self:search()end
    elseif page.count==0 then
        local library,feed=self.catalog:window("library"),self.catalog:window("feed")
        local synced=library or feed
        local loaded=v.location=="feed" and feed or library and Sources.selected(library.source)[v.location]
        local new=not synced and libraryStatus.has_docs==0
        local other=synced and locations[v.location] and not loaded and Selection.limited(v)
            and v.location~="all" and not v.preset and not v.query and not v.category and not v.tag and not v.ready
            and self.catalog.config.library.preview_limit>0
        m.empty=new and "Welcome to Kowise" or "No articles in this view"
        m.hint=new and "Tap to connect Reader" or "Tap to see all loaded items"
        if other then
            m.empty=locations[v.location].." hasn’t been loaded"
            m.hint="Tap to load "..locations[v.location]
        end
        m.emptyTap=function()
            if other then self:loadLocation(v.location) return end
            if new then self:push("settings") else self:setView({location="all"}) end
        end
    end
    return m
end

function Browser:canDownloadNow()
    return self.host:hasToken() and not self.host.transfer and not self.catalog.config.sync.airplane_mode
        and not self.catalog:state("paused_job")
end

function Browser:requestDownload(d,onDownloaded)
    if not State.canQueue(d) then
        self.host:notice("No download needed.") return
    end
    self.files:queue(d.id)
    if self:canDownloadNow() then
        self.host:start(self,"download",{d.id},onDownloaded)
    else
        self.host:notice("Queued for the next sync.")
        self:rebuild()
    end
end

function Browser:swipeArticle(id,direction)
    local action=self.catalog.config.library[direction=="west" and "swipe_left" or "swipe_right"]
    if action=="page" then return false end
    local d=self.catalog:detail(id)
    if d then
        if action=="download" then self:requestDownload(d)
        elseif d.location~=action then self:move(d,action) end
    end
    return true
end

function Browser:detail(id)
    local d=assert(self.catalog:detail(id))
    local entries={}
    local function add(title,sub,tap) entries[#entries+1]=row(title,sub,tap) end
    local function addEdits(destinations)
        local hint=self.catalog.config.sync.local_changes and "Send on next sync" or "Local only (uploads off)"
        for _,loc in ipairs(destinations) do
            if loc~=d.location then
                add(loc=="archive" and "Archive article" or "Move to "..locations[loc],
                    hint,function()self:move(d,loc)end)
            end
        end
        add(d.seen and "Mark as unseen" or "Mark as seen",hint,function()
            if not self.catalog:edit(d.id,"seen",not d.seen,d) then
                self.host:notice("Seen status is being sent or needs review. Open Sync details → Unsynced Changes.")
                return
            end
            self:rebuild()
        end)
    end
    if d.location=="feed" then addEdits({"new","later","archive"}) end
    local status=(locations[d.location] or "Unknown")..": "..State.label(d,self.host.transfer)..
        ", "..(d.reason or "Saved "..Time.age(d.saved))
    if State.canOpen(d) then
        add(d.state=="ready" and "Read article" or "Try opening again",status,function()self:open(id)end)
    elseif State.canQueue(d) then
        if self:canDownloadNow() then
            add("Download now","Fetch only this document",function()self:requestDownload(d)end)
        end
        add(d.state=="removed" and "Restore on device" or "Queue download",status,function()
            self.files:queue(id)
            self:rebuild()
        end)
    end
    if d.location~="feed" then addEdits({"archive","later","new"}) end
    if d.state=="ready" then
        add("Remove download","Remove only the local copy",function()Actions.confirmRemoval(self,d)end)
    end
    add("Edit tags",#d.tags>0 and table.concat(d.tags,", ") or "No tags",function()self:push("tags",id)end)
    add("Notebook","Highlights and notes",function()self:push("notebook",id)end)
    add("Document note",d.notes or "Write a note",function()self:note(d)end)
    add(d.pinned==1 and "Unpin" or "Pin offline","Keep in download selection",
        function()self.files:pin(id,d.pinned~=1) self:rebuild()end)
    local starred=false
    for _,t in ipairs(d.tags) do if t=="shortlist" then starred=true end end
    add(starred and "Remove from Shortlist" or "Add to Shortlist","Change the shortlist tag",
        function()self:toggle(d,"shortlist")end)
    add("Summary & details",d.remote.summary or d.author or d.category or "Info",function()self:info(d)end)
    return d.title,entries
end

local settingsPages={settings=true,librarySettings=true,
    readingSettings=true,syncSettings=true,advanced=true}

function Browser:inSettings()
    if settingsPages[self.mode] then return true end
    -- Shared screens such as Downloads can also open outside Settings.
    for _,entry in ipairs(self.stack) do
        if settingsPages[entry[1]] then return true end
    end
    return false
end

function Browser:buildModel()
    local m
    if self.mode=="library" then
        m=self:library()
    else
        local title,rows,viewPage,viewPages,tools=(self[self.mode] or Actions[self.mode])(self,self.selected)
        if self.mode~="settings" and self:inSettings() then title="Settings → "..title end
        local pages=viewPages or math.max(1,math.ceil(#rows/self.capacity))
        local page=viewPage or math.min(self.sheet_page,pages)
        self.sheet_page=page
        m={page=page,pages=pages,rows={},tabs=tools,header={
            button("‹ Back",function()self:onBack()end,.19),
            button(title,nil,.62,true,20)}}
        if self.readerTags and #self.stack==0 then
            m.header[1]=button(nil,nil,.19)
            m.header[3]=rightButton("Done",function()self:onBack()end,true)
        elseif #self.stack>1 then
            m.header[3]=rightButton("×",function()self:home()end,false,27)
        end
        local start=viewPage and 0 or (page-1)*self.capacity
        for i=start+1,math.min(#rows,start+self.capacity) do m.rows[#m.rows+1]=rows[i] end
        m.emptyTap=function()self:onBack()end
        m.empty="Nothing here yet"
        if self.mode=="tags" then
            m.empty=self.tagQuery and "No matching tags" or "No tags yet"
            m.hint=self.tagQuery and "Tap to clear search" or "Tap to go back"
            if self.tagQuery then m.emptyTap=function()self:clearTagSearch()end end
        end
    end
    local undo
    if self.mode~="library" and self.mode~="tags" and not self.picks and self.catalog:state("undo") then
        undo=button("Undo",function()
            if not self.catalog:undo() then self.host:notice("No change to undo") end
            self:rebuild()
        end,.25,true)
    end
    if m.pages==1 and not m.more then
        if self.mode=="library" and self.view.query and m.summary then
            m.footer={button(nil,nil,.05),button(m.summary,nil,.90,nil,15)}
        end
        if undo and not m.header[3] then
            undo.width=.19
            m.header[3]=undo
        end
        return m
    end
    local previous=button("‹",function()self:onPrevPage()end,.125,true,28)
    local following=rightButton("›",function()self:onNextPage()end,true,28)
    local text="Page "..m.page.." / "..m.pages..(m.more and "+" or "")
    if m.summary then text=text.." ("..m.summary..")" end
    local function jump()self:jump()end
    if self.mode=="library" then
        m.footer={previous,button(text,jump,.75,nil,15),following}
        return m
    end
    m.footer={previous,button(nil,nil,.25),button(text,jump,.25),undo or button(nil,nil,.25),following}
    return m
end
function Browser:input(title,initial,callback,kind)
    if self[1] then self:onCloseDialog() end
    local dialog
    local function close() UI:close(dialog) end
    dialog=require("ui/widget/inputdialog"):new{
        title=title,input=initial or "",text_type=kind=="password" and "password" or nil,
        input_type=kind=="number" and "number" or nil,allow_newline=kind=="multiline",
        buttons={{
            {text="Cancel",id="close",callback=close},
            {text=kind=="search" and "Search" or "Save",is_enter_default=kind~="multiline",callback=function()
                local value=dialog:getInputText()
                close()
                self:invoke(function()callback(value)end)
            end},
        }},
    }
    UI:show(dialog)
    dialog:onShowKeyboard()
end
function Browser:text(title,contents)
    UI:show(require("ui/widget/textviewer"):new{title=title,text=contents})
end
function Browser:jump()
    self:input("Go to page",tostring(self.model.page),function(s)
        local number=tonumber(s)
        if number and number>=1 and number<=self.model.pages then self:turn(math.floor(number)-self.model.page) end
    end,"number")
end
function Browser:search(within)
    local mode=within or self.view.within or "metadata"
    local title=mode=="notes" and "Search notes and highlights" or mode=="text" and "Search article text"
        or "Search title, author, site or tag"
    self:input(title,self.view.query,function(s)
        local v=self.view
        if s:find("%S") then
            if not v.query then v.searchAnchor=self.firstArticle end
            v.query,v.page,v.anchor=s,1,nil
        else
            v=v.previousSearch or v
            v.query,v.anchor,v.searchAnchor=nil,v.searchAnchor,nil
            self.view=v
        end
        -- Hiding Continue reading changes page capacity. This is a new result
        -- set, so don't re-anchor it to the old first row during reflow.
        v.within,v.size=mode,nil
        self:home()
    end)
end
function Browser:info(d)
    local date=function(t) return t and os.date("%Y-%m-%d %H:%M",math.floor(t)) or "Unknown" end
    self:text("Details",table.concat({d.title,d.author or "",d.site or "",
        "\n"..(d.category or "Item")..", "..(d.verified==1 and "Opened successfully" or d.state=="ready" and "Downloaded but unopened" or State.label(d,self.host.transfer))..", "..(pct(d) or "Unstarted"),
        "Saved "..date(d.saved),"Moved "..date(d.moved),"Published "..(d.remote.published_date or "Unknown"),
        "Opened "..date(d.last_read),d.minutes and d.minutes.." min" or "",
        table.concat(d.tags,", "),"\n"..(d.remote.summary or "No summary"),
        d.notes and "\n"..d.notes or "",d.reason or ""},"\n"))
end

function Browser:sort()
    local v=self.view
    local function change(name,reverse)
        self:saveTabOrder(v,name,reverse)
        v.sort,v.reverse,v.page=name,reverse,1
        self:home()
    end
    local rows={row("Reverse order",sorts[v.sort],function()change(v.sort,not v.reverse)end)}
    for _,name in ipairs({"moved","saved","opened","published","length","progress","title","author","category"}) do
        local text=sorts[name]
        if name=="moved" or name=="saved" or name=="published" then text="Date "..text:lower() end
        rows[#rows+1]=row(text,name==v.sort and "Selected" or "Tap to sort",function()change(name,false)end)
    end
    return "Sort",rows
end

function Browser:filter()
    local v=self.view
    local downloaded=v.ready or v.preset=="downloads"
    local function apply(key,offline)
        -- Use the dedicated preset when no other preset needs the slot.
        if offline and not key and not v.scope then
            key,offline="downloads",nil
        end
        v.preset,v.ready,v.page=key,offline,1
        self:setView(v)
    end
    local rows={
        row("Clear filters","Reset this section",function()
            local base=v.previousSearch or v
            self:setView({location=base.location,tab=base.tab,anchor=self.tabAnchors[base.tab]})
        end),
        row("Downloaded",downloaded and "On" or "Off",function()
            if v.preset=="downloads" then return apply(nil,false) end
            apply(v.preset,not downloaded)
        end),
        row("Tags",v.tag or "Any tag",function()self:push("tags")end),
        row("Type",v.category or "Any type",function()self:push("types")end),
        row("Search in",v.query or "Metadata, article text or notes",function()self:push("searchIn")end),
        row("Pin to tabs","Save these filters, search and sort as a tab",function()self:pinTab()end),
    }
    local function preset(key,description,sort)
        local active=v.preset==key
        rows[#rows+1]=row(presets[key],active and "On" or description,function()
            if active then
                v.sort,v.reverse=nil,nil
                return apply(nil,downloaded)
            end
            v.sort,v.reverse=sort,false
            apply(key,downloaded)
        end)
    end
    for _,item in ipairs(filters) do
        if item[1]~="downloads" then preset(item[1],item[3],item[4]) end
    end
    self:hiddenLocations(rows)
    rows[#rows+1]=row("My views","Reopen saved filters and sorts",function()self:push("savedViews")end)
    rows[#rows+1]=row("Save this view","Remember filters and sort locally",function()self:saveView()end)
    rows[#rows+1]=row("List actions","Load next, download in order, or select articles",function()self:push("actions")end)
    return "Filter",rows
end
function Browser:types()
    local v=self.view
    local function choose(kind) v.category=kind v.page=1 v.sort="saved" v.reverse=false self:setView(v) end
    local rows={row("All types","Clear type filter",function()choose(nil)end)}
    for _,r in ipairs(self.catalog:categories(self.view)) do
        rows[#rows+1]=row(r.category,r.n.." items",function()choose(r.category)end)
    end
    return "Document type",rows
end
function Browser:toggle(d,tag)
    -- Apply one addition/removal to the latest set, including tags received
    -- since the editor opened. Never overwrite the entire stale snapshot.
    local remove=false
    for _,name in ipairs(d.tags) do if name==tag then remove=true end end
    local tags={}
    for _,name in ipairs(self.catalog:detail(d.id).tags) do
        if name~=tag then tags[#tags+1]=name end
    end
    if not remove then tags[#tags+1]=tag end
    if not self.catalog:edit(d.id,"tags",tags) then self.host:notice("Check the pending tag change first.") return end
    self:rebuild()
end
function Browser:clearTagSearch()
    self:closeTagSearch()
    self:searchTags("")
end
function Browser:searchTags(value)
    local query=Options.tagName(value)
    self.tagQuery=query~="" and query or nil
    self.sheet_page=1
    self:rebuild()
end

-- A document ID edits one article. A picker chooses one tag for a batch
-- or setting. With neither, the list filters the current library view.
function Browser:tags(target)
    local picker=type(target)=="table" and target
    local d=target and not picker and self.catalog:detail(target)
    local rows,selected,tools={},{},{}
    if d then for _,name in ipairs(d.tags) do selected[name]=true end end
    local query=self.tagQuery
    local searching=self[1] or query
    tools[1]=button(query and not self[1] and "Search: "..query or "Search tags",function()
        if self[1] then self:onCloseDialog() else self:openTagSearch() end
    end,nil,true)
    if searching then tools[2]=button("Clear",function()self:clearTagSearch()end)
    elseif picker and picker.clear then tools[2]=button("Off",function()picker.choose("")end)
    else tools[2]=button(nil) end
    if target then
        tools[#tools+1]=button("New tag",function()
            self:input("Add tag",query,function(s)
                local name=Options.tagName(s)
                if name=="" then return end
                if picker then picker.choose(name)
                elseif not selected[name] then
                    self.tagQuery,self.sheet_page=nil,1
                    self:toggle(d,name)
                end
            end)
        end)
    else
        tools[#tools+1]=button("Any tag",function()
            self.view.tag=nil self.view.page=1 self:setView(self.view)
        end)
    end
    local tags,page,pages
    if target then
        tags,page,pages=self.catalog:tagSuggestions(d and d.id,query,self.sheet_page,self.capacity)
        if query and #tags==0 then
            rows[1]=row("Create tag "..query,nil,function()
                if picker then picker.choose(query) else self:toggle(d,query) end
            end)
        end
    else
        tags,page,pages=self.catalog:tags(self.view,query,self.sheet_page,self.capacity)
    end
    for _,t in ipairs(tags) do
        if d then
            rows[#rows+1]=checkbox(selected[t.name],"#"..t.name,nil,function()self:toggle(d,t.name)end)
        elseif picker then
            rows[#rows+1]=row("#"..t.name,nil,function()picker.choose(t.name)end)
        else
            rows[#rows+1]=row("#"..t.name,t.n.." items",function()
                self.view.tag=t.name self.view.page=1 self.view.sort="saved" self.view.reverse=false
                self:setView(self.view)
            end)
        end
    end
    return d and "Edit tags" or picker and picker.title or "Filter by tag",rows,page,pages,tools
end
function Browser:note(d)
    self:input("Document note",d.notes,function(value)
        local function save()
            if not self.catalog:edit(d.id,"notes",value,d) then
                self.host:notice("A note changed while editing or is being sent. Check Unsynced Changes.")
            end
            self:rebuild()
        end
        if value=="" and d.notes and d.notes~="" then
            self.host:confirm("Clear this article’s document note on the next write sync?",save)
        elseif value~=d.notes then save() end
    end,"multiline")
end
function Browser:notebook(id)
    local rows={}
    local list,page,pages=self.catalog:entries(id,self.sheet_page,self.capacity)
    for _,n in ipairs(list) do
        local status=n.status
        if n.note and n.note~="" then status=status..": "..n.note end
        rows[#rows+1]=row(n.passage or "Reader highlight",status,function()
            self:push("passage",n)
        end)
    end
    return "Notebook",rows,page,pages
end
function Browser:passage(n)
    local rows={}
    local d=self.catalog:detail(n.parent)
    if n.has_anchor==1 and d and d.state=="ready" then
        rows[#rows+1]=row("Go to highlight","Check the local annotation and jump",function()self:open(d.id,n)end)
    end
    rows[#rows+1]=row("Read highlight",n.passage or "Text not supplied",function()
        self:text("Notebook: "..n.status,(n.passage or "Text not supplied").."\n\n"..(n.note or ""))
    end)
    if n.status=="review" then
        rows[#rows+1]=row("Keep local","Stop trying to send this highlight",function()
            self.host:confirm("Keep this passage and note on this Kindle only? Reader stays unchanged.",function()
                self.catalog:markStatus(n.key,"local")
                self:onBack()
            end)
        end)
    end
    return "Notebook: "..n.status,rows
end

function Browser:saveView()
    self:input("Name this view","",function(name)
        name=name:match("^%s*(.-)%s*$")
        if name=="" then return end
        local function save()
            self.catalog.config:saveEntry("saved_views",name,self.view)
            self:home()
        end
        if self.catalog.config.library.saved_views[name] then
            self.host:confirm("Replace the local view “"..name.."”?",save)
        else save() end
    end)
end

function Browser:savedViews(choose)
    local all=self.catalog.config.library.saved_views
    local rows,names={},{}
    for name,v in pairs(all) do
        if name~="" and type(v)=="table" then names[#names+1]=name end
    end
    table.sort(names)
    for _,name in ipairs(names) do
        local v=Settings.view(all[name])
        local detail=(locations[v.location] or "All")..", "..(sorts[v.sort] or "Moved")
        local function forget()
            self.host:confirm("Forget this view? Articles stay on the device.",function()
                self.catalog.config:saveEntry("saved_views",name,nil)
                self:rebuild()
            end)
        end
        if choose then
            rows[#rows+1]=row(name,detail,function()choose(name,v)end)
        else
            rows[#rows+1]=row(name,detail..". Hold to forget",function()
                local tab=self:currentTab(v)
                v.tab=tab and tab.name
                v.tabAnchors=self.tabAnchors
                self.view=v
                self:home()
            end,forget)
        end
    end
    if not choose then
        rows[#rows+1]=row("Save this view","Remember current filters and sort",function()self:saveView()end)
    end
    return "My views",rows
end

-- Count only when displaying the shortcut. Keep one return point, including
-- when the reader closes and reopens the browser after reading a result.
function Browser:downloadSearch()
    local v=self.view
    if not v.query or allDownloads(v) then return end
    local all={location="all",preset="downloads",query=v.query,within=v.within,sort=v.sort,reverse=v.reverse}
    local count=self.catalog:count(all)
    if count==0 then return end
    return row("Search all downloads",matchCount(count),function()
        v.anchor=self.firstArticle
        all.previousSearch=v.previousSearch or v
        self.view=all
        self:home()
    end)
end

function Browser:searchIn()
    local c=self.catalog
    local ready=c.config.library.index_article_text
    local rows={
        row("Metadata","Title, author, site or tag",function()self:search("metadata")end),
        row("Notes & highlights","Document notes and Notebook",function()self:search("notes")end),
    }
    if c:hasFTS() and ready then
        local n=c:indexStatus()
        rows[#rows+1]=row("Article text",n.done.." of "..n.total.." HTML articles indexed",function()self:search("text")end)
    end
    rows[#rows+1]=self:downloadSearch()
    return "Search in",rows
end

require("kowise/tabs")(Browser,row,filters,presets)
require("kowise/preferences")(Browser,row,checkbox,locations,sourceText,Options.scopes)
require("kowise/syncmenu")(Browser,row,Options.scopes)
return Browser
