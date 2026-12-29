local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local widget=helpers.widget
local Actions=require("kowise/actions")
local Settings=require("kowise/settings")

-- Some commands only exist as callbacks. Invoke them without drawing the menu.
local function choose(title,_,rows)
    for _,row in ipairs(rows) do
        if row.title==title then return row.tap() end
    end
    error("Missing action "..title)
end

local function ids(rows)
    local list={}
    for i,row in ipairs(rows) do list[i]=row.id end
    return list
end

local function stories(count)
    local docs={}
    for i=1,count do docs[i]=item(("row%02d"):format(i),{tags={"old"}}) end
    return docs
end

test("reading filters intersect with downloads and saved views retain their sort and tag",function()
    local c=catalog()
    local f=files(c)
    local short=item("short",{reading_progress=0.4,word_count=360,html_content="Body",tags={"plan"}})
    local now=os.date("!%Y-%m-%dT%H:%M:%SZ")
    c:ingest({short,item("long",{word_count=9600,saved_at=now,reading_progress=0.2}),
        item("other",{location="later",word_count=240,saved_at=now})})
    assert(f:save(short))
    f:pin("long",true)
    c:capture(f:readable(short.id),{{text="Body",pos0="a",drawer="lighten"}},0.4)
    c:edit("long","notes","Local note")
    local w=widget(c,f)
    w:toggle(c:detail("short"),"shortlist")
    local matches={downloads="short",quick="short",long="long",recent="long",shortlist="short",
        pinned="long",notebook="short",pending="long,short",continue="long,short"}
    for preset,expected in pairs(matches) do
        local page=c:page({location="new",preset=preset,sort="title"})
        eq(table.concat(ids(page.rows),","),expected)
    end
    local ready=c:page({location="new",preset="continue",ready=true})
    eq(table.concat(ids(ready.rows),","),"short")
    w:saveTabOrder(w.view,"saved",false)
    w:setView({location="new",preset="quick",tag="plan",sort="length"})
    function w:input(_,_,fn)fn("Weekend")end
    w:saveView()
    w:selectTab(w:currentTab({location="later"}))
    assert(not w.view.preset and not w.view.tag)
    w:selectTab(w:currentTab({location="new"}))
    eq(w.view.sort,"saved")
    choose("Weekend",w:savedViews())
    eq(w.view.preset,"quick")
    eq(w.view.tag,"plan")
    eq(w.view.sort,"length")
    eq(table.concat(ids(c:page(w.view).rows),","),"short")
    c:close()
end)

test("tabs sharing a location keep their own sort and anchor through rename, reorder and reopen",function()
    local c=catalog()
    c:ingest(stories(32))
    local source=c.config.source
    c.config:saveTabs({{name="First",location="new"},{name="Second",location="new"}})
    local w=widget(c,files(c))
    w:saveTabOrder(w.view,"title",true)
    w:selectTab(c.config.library.tabs[2])
    w:saveTabOrder(w.view,"saved",false)
    w:selectTab(c.config.library.tabs[1])
    eq(w.view.sort,"title")
    assert(w.view.reverse)
    w:turn(2-w.model.page)
    eq(w.model.page,2)
    local first=w.model.rows[1].id
    local name="Second"
    function w:input(_,_,fn)fn(name)end
    choose("Rename",w:editTab(1))
    eq(c.config.library.tabs[1].name,"First")
    name="  Read  "
    choose("Rename",w:editTab(1))
    choose("Move right",w:editTab(1))
    eq(c.config.library.tabs[2].name,"Read")
    eq(w.view.tab,"Read")
    w:selectTab(c.config.library.tabs[1])
    w:onBack()
    w=widget(c,files(c))
    eq(w.view.tab,"Second")
    eq(w.view.sort,"saved")
    w:selectTab(c.config.library.tabs[2])
    eq(w.model.rows[1].id,first)
    eq(c.config.source,source)
    c:close()
end)

test("pinning at capacity replaces only the chosen tab and keeps independent snapshots",function()
    local c=catalog()
    c.config:saveTabs(Settings.defaultTabs())
    c:ingest({item("walk",{tags={"plan"},word_count=540}),item("other",{word_count=360})})
    local w=widget(c,files(c))
    w:setView({location="new",preset="quick",tag="plan",query="walk",sort="length",reverse=true})
    local before=c.config.library.tabs
    function w:input(_,_,fn)fn("Weekend")end
    w:pinTab()
    eq(w.mode,"replaceTab")
    local _,choices=w:replaceTab(w.selected)
    choices[4].tap()
    eq(w.view.tab,"Weekend")
    for i,tab in ipairs(before) do
        if i~=4 then eq(c.config.library.tabs[i].name,tab.name) end
    end
    choose("Tags",w:tabChoices(2))
    w.selected.choose("plan")
    c.config:saveEntry("saved_views","Later books",{location="later",category="epub"})
    choose("My views",w:tabChoices(3))
    choose("Later books",w:savedViews(w.selected))
    c.config:saveEntry("saved_views","Later books",nil)
    local tabs=c.config.library.tabs
    eq(tabs[2].tag,"plan")
    eq(tabs[3].location,"later")
    eq(tabs[3].category,"epub")
    w:selectTab(tabs[1])
    assert(not w.view.query and not w.view.tag and not w.view.preset)
    w:selectTab(tabs[4])
    eq(w.view.query,"walk")
    eq(w.view.preset,"quick")
    eq(w.view.tag,"plan")
    assert(w.view.reverse and w.view.sort=="length")
    eq(w.model.rows[1].id,"walk")
    c:close()
end)

test("removing the active tab picks a fallback and restoring tabs preserves sources",function()
    local c=catalog()
    c.config:set("library","locations",{"later"})
    c.config:saveTabs({{name="First",location="new"},{name="Second",location="later"}})
    local w=widget(c,files(c))
    choose("Remove tab",w:editTab(1))
    eq(w.view.tab,"Second")
    eq(#c.config.library.tabs,1)
    assert(not Settings.readTabs({}))
    local tooMany=Settings.defaultTabs()
    tooMany[#tooMany+1]={name="Extra",location="all"}
    assert(not Settings.readTabs(tooMany))
    function w:input(_,_,fn)fn("Ready")end
    w:setView({location="later",ready=true})
    w:pinTab()
    eq(#c.config.library.tabs,2)
    eq(w.view.tab,"Ready")
    choose("Restore default tabs",w:libraryTabs())
    for i,tab in ipairs(Settings.defaultTabs()) do eq(c.config.library.tabs[i].name,tab.name) end
    eq(w.view.location,"later")
    eq(c.config.source,"later")
    c:close()
end)

test("limits persist independently and source and full inventory changes need approval",function()
    local path=os.getenv("KOWISE_TMPDIR").."/settings.db"
    local c=catalog(path)
    local Sources=require("kowise/sources")
    eq(Sources.fromList({"inbox","later","archive","shortlist"}),nil)
    eq(Sources.selected().feed,nil)
    eq(Sources.fromList({"feed"}),"feed")
    eq(Sources.fromList({"feed","inbox"}),"new,feed")
    eq(Sources.fromList({"inbox","later","archive","shortlist","feed"}),"new,later,archive,shortlist,feed")
    eq(table.concat(Sources.list(Sources.selected("new,feed")),","),"inbox,feed")
    c.config:set("library","locations",{"feed"})
    local approve
    local w=widget(c,files(c),{confirm=function(_,_,cb)approve=cb end})
    local answer="25"
    function w:input(_,_,fn)fn(answer)end
    w:editLimit("preview_limit")
    answer="5"
    w:editLimit("recent_count")
    eq(w.view.location,"feed")
    local selected=Sources.selected(c.config.source)
    w:push("sources",selected)
    choose("All locations",w:sources(selected))
    assert(selected.feed and selected.new and selected.archive)
    w:onBack()
    eq(c.config.source,"feed")
    selected={later=true,archive=true}
    w:push("sources",selected)
    choose("Apply",w:sources(selected))
    eq(c.config.source,"later,archive")
    eq(w.view.location,"all")
    choose("Full inventory",w:advanced())
    eq(c.config.library.preview_limit,25)
    approve()
    c:close()
    c=catalog(path)
    eq(c.config.library.preview_limit,0)
    eq(c.config.downloads.recent_count,5)
    eq(c.config.source,"later,archive")
    c:close()
end)

test("downloads resume in approved order without fetching other queued copies or uploading edits",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/approved.db")
    local h=helpers.machine(c)
    local f=h.files
    local rows={}
    for i,id in ipairs({"a","b","c","d","e","f","g"}) do
        rows[i]=item(id,{tags=i<=4 and {"weekday"} or {"weekend"},html_content="Body"})
    end
    c:ingest(rows)
    assert(f:save(rows[2]))
    c.config:set("sync","local_changes",true)
    c:edit("b","notes","unsent")
    local queued=c:forDownload({location="new",sort="title",reverse=true,tag="weekend"},2)
    eq(table.concat(ids(queued),","),"g,f")
    eq(#f:jobs("manual",3),0)
    f:enqueue(ids(queued))
    eq(table.concat(ids(f:jobs("manual",3)),","),"g,f")
    local requests={}
    helpers.transport.fetch=function(q)
        requests[#requests+1]=q.op.."/"..q.id
        if #requests==2 then return {code=0,reason="Paused"} end
        return helpers.listed({item(q.id,{html_content="Body"})})
    end
    local immediate=c:forDownload({location="new",sort="title",reverse=true,tag="weekday"},10)
    eq(table.concat(ids(immediate),","),"d,c,a")
    h:start(nil,"download",f:enqueue(ids(immediate)))
    eq(c:state("paused_job").attempted,1)
    assert(h.transferResult.resumable)
    h:resumeTransfer()
    eq(c:state("paused_job"),nil)
    eq(table.concat(requests,","),"body/d,body/c,body/c,body/a")
    assert(f:readable("d") and f:readable("c") and f:readable("a"))

    requests={}
    local w=widget(c,f,h)
    w:requestDownload(c:detail("e"))
    eq(table.concat(requests,","),"body/e")
    assert(f:readable("e"))
    eq(table.concat(ids(f:jobs("manual",3)),","),"g,f")
    eq(c:detail("b").pending,1)
    c:close()
end)

test("multi-select spans pages, tags are additive and each group has one Undo",function()
    local c=catalog()
    c:ingest(stories(32))
    local w=widget(c,files(c))
    local function selectTwo()
        w:setView({location="new",sort="title"})
        w.picks={}
        Actions.pick(w,c:detail("row01"))
        w:turn(1)
        eq(w.model.page,2)
        local other=w.model.rows[1].id
        Actions.pick(w,c:detail(other))
        eq(table.concat(ids(w.picks),","),"row01,"..other)
        return other
    end
    local other=selectTwo()
    choose("Archive selected",Actions.reviewPicks(w,w.picks))
    eq(c:detail("row01").location,"archive")
    eq(c:detail(other).location,"archive")
    eq(c:detail("row02").location,"new")
    assert(c:undo())
    eq(c:status().edits,0)
    eq(c:detail(other).location,"new")
    eq(selectTwo(),other)
    choose("Add tag",Actions.reviewPicks(w,w.picks))
    w.selected.choose("weekend")
    eq(table.concat(c:detail("row01").tags,","),"old,weekend")
    eq(table.concat(c:detail(other).tags,","),"old,weekend")
    eq(table.concat(c:detail("row02").tags,","),"old")
    assert(c:undo())
    eq(table.concat(c:detail(other).tags,","),"old")
    eq(c:status().edits,0)

    eq(c:editMany({"row01",other},"location","archive"),2)
    c:setChange({id=other,field="location"},"review","Changed remotely")
    eq(c:state("undo"),nil)
    eq(c:undo(),false)
    eq(c:detail("row01").location,"archive")
    eq(c:status().edits,2)
    c:close()
end)

test("enabling local uploads requires consent and leaves reading position alone",function()
    local c=catalog()
    c.config:set("sync","local_changes",false)
    c.config:set("sync","reading_position",true)
    local approve
    local w=widget(c,files(c),{confirm=function(_,_,apply)approve=apply end})
    choose(require("kowise/options").flags.local_changes[1],w:syncSettings())
    assert(not c.config.sync.local_changes)
    approve()
    assert(c.config.sync.local_changes and c.config.sync.reading_position)
    c:close()
end)

test("finish respects tag conflicts and Undo restores manual tags and Feed location",function()
    local c=catalog()
    c:ingest({item("tagged"),item("incoming",{location="feed"})})
    c.config:set("reading","finish_tag"," #kindle ")
    assert(c:edit("tagged","tags",{"manual"}))
    local op=helpers.firstChange(c)
    c:setChange(op,"review","Check tags",op.base)
    eq(c:finish("tagged"),false)
    eq(helpers.firstChange(c).state,"review")
    eq(table.concat(c:detail("tagged").tags),"manual")
    c:resolve("tagged","tags",true)
    c:finish("tagged")
    c:finish("tagged")
    eq(table.concat(c:detail("tagged").tags,","),"kindle,manual")
    eq(c:detail("tagged").location,"new")
    assert(c:undo())
    c.config:set("reading","finish_tag","")
    c:finish("tagged")
    eq(table.concat(c:detail("tagged").tags),"manual")
    c.config:set("reading","auto_archive",true)
    c:finish("incoming")
    eq(c:detail("incoming").location,"archive")
    assert(c:undo())
    eq(c:detail("incoming").location,"feed")
    c:close()
end)

test("tag search spans SQL pages, prioritizes selected tags and resets pagination",function()
    local c=catalog()
    local tags={}
    for i=1,52 do tags[i]=("tag-%02d"):format(i) end
    c:ingest({item("many",{tags=tags}),item("another",{location="later",tags={"z-last"}})})
    local view={location="new"}
    local rows,page,pages=c:tags(view,nil,math.huge,25)
    eq(page,pages)
    assert(page>1 and #rows<=25)
    eq(rows[#rows].name,"tag-52")
    eq(c:tags(view,"51",1,25)[1].name,"tag-51")
    c.config:set("library","preview_limit",1)
    helpers.sync(c,function()
        return helpers.listed({item("another",{location="later",tags={"z-last"}})},"next")
    end)
    eq(#c:tags(view,"51",1,25),0)
    eq(c:tagSuggestions("another",nil,1,25)[1].name,"z-last")
    eq(#c:tagSuggestions("another","no-such-tag",1,25),0)
    local w=widget(c,files(c))
    w:push("tags","another")
    w:turn(1)
    assert(w.sheet_page>1)
    w:searchTags("  #TAG-51 ")
    eq(w.sheet_page,1)
    local matches=c:tagSuggestions("another",w.tagQuery,1,25)
    eq(#matches,1)
    w:toggle(c:detail("another"),matches[1].name)
    eq(table.concat(c:detail("another").tags,","),"tag-51,z-last")
    w:clearTagSearch()
    eq(w.tagQuery,nil)
    eq(w.sheet_page,1)
    c:close()
end)

test("tap, hold and swipe route to the right action and keep the article on rotation",function()
    local display=helpers.display
    local c=catalog()
    c:ingest(stories(40))
    c.config:set("library","swipe_left","archive")
    c.config:set("library","swipe_right","download")
    local calls={}
    local w=widget(c,files(c),{hasToken=function()return true end,start=function(_,_,kind,only)
        calls[#calls+1]={kind=kind,ids=only}
    end})
    display.paint(w)
    display.tap(w,"Sync","hold")
    eq(w.mode,"sync")
    eq(#calls,0)
    w:onBack()
    display.paint(w)
    display.tap(w,"Sync")
    eq(calls[1].kind,"sync")
    w:onSwipe(nil,{direction="west"})
    eq(w.model.page,2)
    w:onSwipe(nil,{direction="east"})
    eq(w.model.page,1)
    w:turn(2)
    local first=w.model.rows[1]
    display.w,display.h=display.h,display.w
    w:onScreenResize()
    display.paint(w)
    display.tap(w,first.title,"hold")
    eq(w.selected,first.id)
    w:onBack()
    display.paint(w)
    local pos=display.find(first.title)
    w:onSwipe(nil,{direction="east",pos=pos})
    eq(calls[2].kind,"download")
    eq(calls[2].ids[1],first.id)
    w:onSwipe(nil,{direction="west",pos=pos})
    eq(c:detail(first.id).location,"archive")
    display.w,display.h=display.h,display.w
    c:close()
end)
