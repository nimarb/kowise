local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget,display=helpers.sync,helpers.listed,helpers.widget,helpers.display

test("per-view sort, offline tag filter and in-place tagging use real KOReader events",function()
    local c=catalog()
    c:ingest({item("old",{last_moved_at="2026-03-01T04:30:01Z",tags={"ski"}}),
        item("new",{saved_at="2025-03-02T01:00:00Z"})})
    local w=widget(c,files(c),{notice=function(_,s)error(s)end})
    display.tap(w,"Moved ↓")
    display.tap(w,"Date saved")
    assert(display.find("A day new").y<display.find("A day old").y)
    display.tap(w,"A day old","hold")
    display.tap(w,"Add to Shortlist")
    display.tap(w,"‹ Back")
    display.tap(w,"Filter")
    display.tap(w,"Shortlist")
    eq(w.model.rows[1].title,"A day old")
    eq(#w.model.rows,1)
    display.tap(w,"Inbox")
    eq(w.view.sort,"saved")
    c:close()
end)

test("sync center makes missing items and queued work visible without network",function()
    local c=catalog()
    c:ingest({item("a"),item("b",{location="archive"})})
    local w=widget(c,files(c),{notice=function(_,s)error(s)end})
    display.tap(w,"A day a")
    display.tap(w,"Queue download")
    display.tap(w,"‹ Back")
    display.tap(w,"Sync","hold")
    display.find("1 queued, 0 failed, 0 text only")
    display.tap(w,"Settings")
    display.tap(w,"Downloads")
    display.tap(w,"Download selection")
    display.tap(w,"Active + Archive")
    w:onBack() w:onBack() display.paint(w)
    display.find("0 of 2 ready")
    display.tap(w,"Settings")
    display.find("Reader access token")
    c:close()
end)

test("library and settings header text shares a baseline at different font sizes",function()
    local c=catalog()
    local w=widget(c,files(c),{hasToken=function()return true end})
    for _,dims in ipairs({{600,800},{1264,1680},{1794,2194}}) do
        display.w,display.h=dims[1],dims[2]
        w:onScreenResize()
        display.paint(w)
        local baseline=display.find("Menu").baseline
        eq(display.find("KOWise").baseline,baseline)
        eq(display.find("Sync").baseline,baseline)
        display.tap(w,"Menu")
        eq(display.find("Settings").baseline,display.find("‹ Back").baseline)
        display.find("Configured. Tap to change token on save")
        display.tap(w,"Library")
        eq(display.find("Settings → Library").baseline,display.find("‹ Back").baseline)
        display.tap(w,"×")
    end
    display.w,display.h=1264,1680
    c:close()
end)

test("close, article actions and page arrows share the same column across menus",function()
    local c=catalog()
    local docs={}
    for i=1,16 do docs[i]=item("row-"..i) end
    c:ingest(docs)
    local w=widget(c,files(c))
    for _,dims in ipairs({{600,800},{1264,1680},{1794,2194},{1024,758}}) do
        display.w,display.h=dims[1],dims[2]
        w:onScreenResize()
        display.paint(w)
        local close=display.find("×")
        local center=close.x+close.w/2
        local function checkColumn()
            for _,box in ipairs(display.items) do
                if box.text=="×" or box.text=="•••" or box.text=="›" then
                    assert(math.abs(box.x+box.w/2-center)<=1,box.text)
                end
            end
        end
        checkColumn()
        display.tap(w,"•••")
        eq(w.mode,"detail")
        display.tap(w,"‹ Back")
        display.tap(w,"›")
        eq(w.model.page,2)
        display.tap(w,"‹")
        display.tap(w,"Menu")
        checkColumn()
        display.tap(w,"Library")
        checkColumn()
        display.tap(w,"×")
        eq(w.mode,"library")
    end
    display.w,display.h=1264,1680
    c:close()
end)

local function center(text)
    local box=display.find(text)
    return box.x+box.w/2
end

test("toolbar, footer and side controls stay aligned through edits and transfers",function()
    local c=catalog()
    local docs={}
    for i=1,16 do docs[i]=item("story"..i) end
    c:ingest(docs)
    local w=widget(c,files(c))
    for _,dims in ipairs({{600,800},{758,1024},{1024,758},{1794,2194}}) do
        display.w,display.h=dims[1],dims[2]
        w:onScreenResize()
        display.paint(w)
        for i,b in ipairs(w.model.tools) do
            assert(math.abs(center(b.text)-center(w.model.stats[i].text))<=1)
        end
        local page=w.model.footer[3].text
        local actions,edge=center("Actions"),center("×")
        assert(math.abs(center(page)-display.w/2)<=1)
        local footer=display.lines[#display.lines]
        eq(footer,display.h-w.foot)
        assert(footer-display.lines[#display.lines-1]>=w.rowh)
        c:edit("story1","location","archive")
        w:rebuild()
        display.paint(w)
        eq(center("Actions"),actions)
        assert(math.abs(center(w.model.footer[3].text)-display.w/2)<=1)
        display.tap(w,"Undo")
        display.tap(w,"Actions")
        eq(w.model.header[3],nil)
        display.tap(w,"Storage")
        assert(math.abs(center("×")-edge)<=1)
        display.tap(w,"×")
        w.host.transfer={text="Downloading"}
        w:rebuild()
        display.paint(w)
        assert(math.abs(center("Pause")-edge)<=1)
        w.host.transfer=nil
    end
    display.w,display.h=1264,1680
    c:close()
end)

test("progress, mixed covers and checkboxes preserve article alignment",function()
    local c=catalog()
    c:ingest({item("a"),item("b",{reading_progress=0.58}),item("c")})
    local w=widget(c,files(c))
    for _,compact in ipairs({true,false}) do
        w.compact=compact
        w:rebuild()
        w.model.rows[2].cover="missing.png"
        display.paint(w)
        local dots={}
        for _,box in ipairs(display.items) do
            if box.text=="•••" then dots[#dots+1]=box end
        end
        eq(dots[2].y-dots[1].y,w.rowh)
        eq(dots[3].y-dots[2].y,w.rowh)
        assert(display.find("58%").y>=dots[2].y+dots[2].h)
        eq(display.find("A day a").x,display.find("A day b").x)
        eq(display.find("A day c").x,display.find("A day b").x)
        eq(display.find("A day a").x>display.w*0.1,not compact)
    end
    display.tap(w,"Actions")
    display.tap(w,"Select articles")
    local first=w.model.rows[1]
    eq(display.find(first.title).x,display.find(first.sub).x)
    display.tap(w,"☐")
    eq(display.checked(first.title),true)
    display.tap(w,"Cancel")
    display.tap(w,"Menu")
    display.tap(w,"Reading")
    eq(display.find("Compact list").x,display.find("More titles, no covers").x)
    eq(display.find("Compact list").x,display.find("Swipe left").x)
    c:close()
end)

test("Menu and the title open the first settings page directly",function()
    local c=catalog()
    local w=widget(c,files(c))
    for _,button in ipairs({"Menu","KOWise"}) do
        display.tap(w,button)
        eq(w.mode,"settings")
        eq(w.model.page,1)
        display.find("Settings")
        eq(w.model.header[3],nil)
        display.find("Reader access token")
        display.tap(w,"Downloads")
        display.find("Settings → Downloads")
        display.tap(w,"Storage")
        display.find("Settings → Storage")
        display.find("×")
        display.tap(w,"‹ Back")
        eq(w.mode,"downloadSettings")
        display.tap(w,"‹ Back")
        eq(w.mode,"settings")
        display.tap(w,"‹ Back")
        eq(w.mode,"library")
    end
    display.tap(w,"Menu")
    display.tap(w,"Library")
    display.find("Settings → Library")
    display.tap(w,"×")
    eq(w.mode,"library")
    eq(#w.stack,0)
    display.tap(w,"Actions")
    display.tap(w,"Settings")
    display.find("×")
    display.tap(w,"‹ Back")
    eq(w.mode,"actions")
    eq(w.model.header[3],nil)
    display.tap(w,"‹ Back")
    eq(w.mode,"library")
    c:close()
end)

test("only nested screens offer a shortcut back to the library",function()
    local c=catalog()
    c:ingest({item("story")})
    local w=widget(c,files(c))
    for _,button in ipairs({"Filter","Moved ↓","Actions","•••","0 pending","Sync"}) do
        display.tap(w,button,button=="Sync" and "hold" or "tap")
        eq(w.model.header[3],nil)
        display.tap(w,"‹ Back")
        eq(w.mode,"library")
    end
    display.tap(w,"Filter")
    display.tap(w,"Tags")
    display.tap(w,"×")
    eq(w.mode,"library")
    eq(#w.stack,0)
    c:close()
end)

test("the downloaded count toggles the local copies filter",function()
    local c=catalog()
    local f=files(c)
    local docs={}
    for i=1,4 do docs[i]=item("story"..i,{html_content="Contents"}) end
    c:ingest(docs)
    for i=1,3 do assert(f:save(docs[i])) end
    local w=widget(c,f)
    display.tap(w,"3 downloaded")
    eq(#w.model.rows,3)
    display.tap(w,"3 downloaded")
    eq(#w.model.rows,4)
    c:close()
end)

local function tapFilter(w,label)
    display.tap(w,w.model.tools[1].text)
    while w.model.page<w.model.pages do
        for _,r in ipairs(w.model.rows) do
            if r.title==label then return display.tap(w,label) end
        end
        w:onNextPage()
        display.paint(w)
    end
    display.tap(w,label)
end

test("reading filters preserve the tab, combine with downloads and reopen from My views",function()
    local c=catalog()
    local f=files(c)
    local short=item("short",{reading_progress=0.4,word_count=360,html_content="Body",tags={"plan"}})
    c:ingest({short,item("long",{word_count=9600}),item("other",{location="later",word_count=240})})
    assert(f:save(short))
    local w=widget(c,f)
    tapFilter(w,"Downloaded")
    eq(#w.model.rows,1)
    eq(w.model.rows[1].id,"short")
    tapFilter(w,"In progress")
    eq(w.view.ready,true)
    eq(w.view.sort,"opened")
    eq(w.view.location,"new")
    eq(w.model.rows[1].id,"short")
    tapFilter(w,"Downloaded")
    tapFilter(w,"Long reads")
    eq(w.model.rows[1].id,"long")
    tapFilter(w,"Quick reads")
    eq(w.view.sort,"length")
    eq(#w.model.rows,1)
    eq(w.model.rows[1].id,"short")
    tapFilter(w,"Tags")
    display.tap(w,"#plan")
    function w:input(_,_,fn)fn("Weekend")end
    tapFilter(w,"Save this view")
    tapFilter(w,"Clear filters")
    eq(#w.model.rows,2)
    tapFilter(w,"My views")
    display.tap(w,"Weekend")
    eq(w.view.preset,"quick")
    eq(w.view.tag,"plan")
    eq(#w.model.rows,1)
    tapFilter(w,"Quick reads")
    eq(w.view.preset,nil)
    eq(w.view.tag,"plan")
    c:close()
end)

test("filters follow tab changes and the second filter page works on small screens",function()
    display.w,display.h=758,1024
    local c=catalog()
    local f=files(c)
    local now=os.date("!%Y-%m-%dT%H:%M:%SZ")
    c:ingest({item("old"),item("new",{saved_at=now}),item("archived",{location="archive",saved_at=now})})
    f:pin("old",true)
    c:edit("new","notes","Local note")
    local w=widget(c,f)
    tapFilter(w,"Recent")
    eq(#w.model.rows,1)
    eq(w.model.rows[1].id,"new")
    display.tap(w,"Archive")
    eq(w.model.rows[1].id,"archived")
    display.tap(w,"Inbox")
    tapFilter(w,"Pinned")
    eq(w.model.rows[1].id,"old")
    tapFilter(w,"Notebook")
    eq(#w.model.rows,0)
    tapFilter(w,"Changes")
    eq(w.model.rows[1].id,"new")
    display.w,display.h=1264,1680
    c:close()
end)

test("reading time follows the measured title without reserving an empty line",function()
    local c=catalog()
    c:ingest({item("short",{word_count=360}),item("long",{title=string.rep("words ",20),word_count=800})})
    local w=widget(c,files(c))
    local short=display.find("A day short")
    local long=display.find(string.rep("words ",20))
    assert(long.fontSize<short.fontSize and long.h>short.h)
    for _,r in ipairs(w.model.rows) do
        local title,meta=display.find(r.title),display.find(r.sub)
        local gap=meta.y-title.y-title.h
        assert(gap>=0 and gap<meta.h/4)
    end
    c:close()
end)

test("five articles fit in portrait and the fifth still opens its own menu",function()
    local c=catalog()
    local docs={}
    for i=1,6 do docs[i]=item("row-"..i,{title=string.rep("A longer title ",6)..i,word_count=i*240}) end
    c:ingest(docs)
    local w=widget(c,files(c))
    for _,dims in ipairs({{560,744},{600,800},{1120,1488},{1264,1680},{1794,2194}}) do
        display.w,display.h=dims[1],dims[2]
        w:onScreenResize()
        display.paint(w)
        eq(#w.model.rows,5)
        local last=w.model.rows[5]
        local meta=display.find(last.sub)
        assert(meta.y+meta.h<display.h-w.foot)
        display.tap(w,last.title,"hold")
        eq(w.mode,"detail")
        eq(w.selected,last.id)
        w:onBack()
        w:onNextPage()
        eq(#w.model.rows,1)
        eq(w.model.rows[1].id,"row-6")
        w:onPrevPage()
    end
    display.w,display.h=1264,1680
    c:close()
end)

test("portrait and landscape repaint long rows, large text and compact mode within the screen",function()
    local c=catalog()
    local docs={}
    for i=1,20 do docs[i]=item("a"..i,{title=string.rep("Über 知識 ",25),
        tags={"deep","reference","travel","longer_tag","another","science","latest"}}) end
    c:ingest(docs)
    local w=widget(c,files(c))
    for _,dims in ipairs({{1264,1680},{1680,1264},{600,800},{800,600},{758,1024},{1024,758},
        {1072,1448},{1448,1072},{1236,1648},{1648,1236}}) do
        display.w,display.h=dims[1],dims[2]
        for _,compact in ipairs({true,false}) do
            for _,large in ipairs({true,false}) do
                w.compact,w.large=compact,large
                w:onScreenResize()
                display.paint(w)
                assert(#w.model.rows>=2)
                local i=w.model.page
                w:onSwipe(nil,{direction="west"})
                eq(w.model.page,i+1)
                w:onSwipe(nil,{direction="east"})
                eq(w.model.page,i)
            end
        end
    end
    display.w,display.h=1264,1680
    c:close()
end)

test("older Paperwhite rotation keeps the first visible article on screen and the new tap targets work",function()
    local c=catalog()
    local docs={}
    for i=1,40 do docs[i]=item(("pw-%02d"):format(i)) end
    c:ingest(docs)
    display.w,display.h=758,1024
    local w=widget(c,files(c))
    w:turn(3)
    local first=w.model.rows[1].title
    display.w,display.h=1024,758
    w:onScreenResize()
    display.paint(w)
    display.tap(w,first,"hold")
    eq(w.mode,"detail")
    eq("A day "..w.selected,first)
    display.w,display.h=1264,1680
    c:close()
end)

test("limits are editable on a small Paperwhite without syncing and persist independently",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/settings.db",758)
    c.config:set("library","locations",{"inbox","later","archive","shortlist"})
    local confirm=false
    local h={hasToken=function()return true end,notice=function(_,s)error(s) end,
        confirm=function(_,_,cb) if confirm then cb() end end}
    display.w,display.h=758,1024
    local w=widget(c,files(c),h)
    local answer="25"
    function w:input(_,_,fn)fn(answer)end
    w:push("settings")
    display.paint(w)
    display.tap(w,"Library")
    display.tap(w,"Preview limit")
    eq(c.config.library.preview_limit,25)
    display.tap(w,"Load from")
    display.tapCheckbox(w,"All locations",true)
    display.tapCheckbox(w,"Inbox",false)
    display.tap(w,"Apply")
    eq(c.config.source,"new")
    display.tap(w,"Load from")
    display.tapCheckbox(w,"Archive",false)
    w:onBack()
    display.paint(w)
    eq(c.config.source,"new")
    display.tap(w,"Load from")
    display.tapCheckbox(w,"Inbox",true)
    display.tapCheckbox(w,"Archive",false)
    display.tapCheckbox(w,"Later",false)
    display.tap(w,"Apply")
    eq(c.config.source,"later,archive")
    eq(w.view.location,"all")
    answer="5"
    w:onBack() display.paint(w)
    display.tap(w,"Downloads")
    display.tap(w,"Downloads per sync")
    c:close()
    eq(c.config.downloads.per_sync,5)
    eq(c.config.library.preview_limit,25)
    w:onBack() display.paint(w)
    display.tap(w,"Advanced")
    display.tap(w,"Full inventory")
    eq(c.config.library.preview_limit,25)
    confirm=true
    display.tap(w,"Full inventory")
    eq(c.config.library.preview_limit,0)
    eq(c.config.downloads.per_sync,5)
    display.w,display.h=1264,1680
    c:close()
end)

test("download next respects tag and sort, skips ready files, keeps order offline and fetches only approved IDs",function()
    local c=catalog(nil,1264)
    local f=files(c)
    eq(c.config.library.preview_limit,100)
    eq(c.config.downloads.per_sync,10)
    c.config:set("downloads","per_sync",2)
    local rows={}
    for i,id in ipairs({"a","b","c","d","e"}) do
        rows[i]=item(id,{tags=i==1 and {} or {"weekend"},html_content="Body"})
    end
    c:ingest(rows)
    f:save(rows[2])
    local w=widget(c,f)
    w:setView({location="new",sort="title",reverse=true,tag="weekend"})
    display.paint(w)
    display.tap(w,"Actions")
    display.tap(w,"Download next 2")
    display.find("1. A day e")
    display.find("2. A day d")
    eq(#f:jobs("manual",3),0)
    display.tap(w,"Queue for sync")
    w:setView({location="new",sort="title"})
    local jobs=f:jobs("manual",3)
    eq(#jobs,2)
    eq(jobs[1].id,"e")
    eq(jobs[2].id,"d")
    local received={}
    w.host.hasToken=function()return true end
    w.host.start=function(_,b,kind,only)
        eq(kind,"download")
        local r=sync(c,function(q)
            eq(q.op,"body")
            received[#received+1]=q.id
            return listed({item(q.id,{html_content="offline"})})
        end,{files=f,scope="manual",phase="files",ids=only})
        eq(r.ready,2)
    end
    display.paint(w)
    display.tap(w,"Actions")
    display.tap(w,"Download next 2")
    display.find("1. A day a")
    display.find("2. A day c")
    display.tap(w,"Download now")
    eq(table.concat(received,","),"a,c")
    eq(#f:jobs("manual",3),2)
    c:close()
end)

test("multi-select spans pages, tags are additive and group archive has a single Undo",function()
    local c=catalog()
    local f=files(c)
    local rows={}
    for i=1,18 do rows[i]=item(("row%02d"):format(i),{tags={"old"}}) end
    c:ingest(rows)
    local w=widget(c,f)
    local function selectTwo()
        display.tap(w,"Actions")
        display.tap(w,"Select articles")
        display.tapCheckbox(w,"A day row01",false)
        display.tap(w,"›")
        local other=w.model.rows[1].id
        display.tapCheckbox(w,"A day "..other,false)
        display.tap(w,"Review")
        display.find("2 selected")
        return other
    end
    local other=selectTwo()
    display.tap(w,"Archive selected")
    eq(c:detail("row01").location,"archive")
    eq(c:detail(other).location,"archive")
    eq(c:detail("row02").location,"new")
    display.tap(w,"Undo")
    eq(c:status().edits,0)
    eq(c:detail(other).location,"new")
    w:turn(-1)
    display.paint(w)
    selectTwo()
    c:ingest({item("elsewhere",{location="archive",tags={"weekend"}})})
    display.tap(w,"Add tag")
    display.tap(w,"Search tags")
    display.type(w,"eek")
    display.tap(w,"#weekend")
    eq(table.concat(c:detail("row01").tags,","),"old,weekend")
    eq(table.concat(c:detail(other).tags,","),"old,weekend")
    display.tap(w,"Undo")
    eq(table.concat(c:detail(other).tags,","),"old")
    eq(c:status().edits,0)
    c:close()
end)

test("rebuild with a resume shortcut and Undo fits an older Paperwhite in both orientations",function()
    local c=catalog()
    local f=files(c)
    local d=item("last",{html_content="Last article",title=string.rep("A very long title ",12)})
    c:ingest({d,item("other")})
    f:save(d)
    c:capture(f:readable("last"),nil,0.12)
    c:edit("other","notes","note")
    c.config:set("reading","large_text",true)
    local w=widget(c,f)
    for _,size in ipairs({{600,800},{800,600},{758,1024},{1024,758}}) do
        display.w,display.h=size[1],size[2]
        w:onScreenResize()
        display.paint(w)
        display.find("Continue reading (12%): "..d.title)
        display.find("Undo")
        display.tap(w,"Actions")
        display.tap(w,"Select articles")
        display.find("Review")
        display.tap(w,"Cancel")
    end
    display.w,display.h=1264,1680
    c:close()
end)

test("new profiles enable plain formatting and media while each upload switch stays off",function()
    local path=os.getenv("KOWISE_TMPDIR").."/defaults.db"
    local c=catalog(path,758)
    local downloads,reading,uploads=c.config.downloads,c.config.reading,c.config.sync
    assert(downloads.external and downloads.covers and downloads.inline_images and reading.simplify_formatting)
    assert(not uploads.upload_edits and not uploads.upload_highlights and not uploads.reading_position and not reading.auto_archive)
    local w=widget(c,files(c))
    w:push("advanced")
    local found={}
    for _,screen in ipairs({"advanced","readingSettings","syncSettings"}) do
        local _,rows=w[screen](w)
        for _,r in ipairs(rows) do
            found[r.title]=r.checked
            if r.title=="Allow external downloads" or r.title=="Simplify article formatting" then
                eq(r.checked,true)
                r.tap()
            end
        end
    end
    eq(found["Upload highlights and notes to Readwise"],false)
    eq(found["Sync reading position"],false)
    eq(found["Upload moves, tags and article notes"],false)
    c:close()
    c=catalog(path,758)
    eq(c.config.downloads.external,false)
    eq(c.config.reading.simplify_formatting,false)
    local f=files(c)
    local d=item("clean",{html_content=[[<h2 style="font-size:900px;color:red">Heading</h2>
        <script>evil()</script><p style="color:red">Text</p><img src="https://images.invalid/a">]],
        image_url="https://images.invalid/b"})
    c:ingest({d})
    assert(f:save(d,function()error("external downloads disabled") end))
    local h=assert(io.open(f:readable(d.id),"rb"))
    local body=h:read("*a")
    h:close()
    assert(body:find("<h2>Heading</h2>",1,true))
    for _,term in ipairs({"evil","color:","900px","https:","<style>"}) do
        assert(not body:find(term,1,true))
    end
    c:close()
end)

test("finish tag is optional, preserves pending edits and skips conflicts",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("tagged")})
    local w=widget(c,f)
    w:push("readingSettings")
    display.paint(w)
    function w:input(_,_,fn)fn(" #kindle ")end
    display.tap(w,"Tag finished articles")
    display.tap(w,"New tag")
    eq(c.config.reading.finish_tag,"kindle")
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
    display.tap(w,"Tag finished articles")
    display.tap(w,"Off")
    c:finish("tagged")
    eq(table.concat(c:detail("tagged").tags),"manual")
    c:close()
end)

test("tags page through SQL, searchable across pages, clearing search returns to the start",function()
    local c=catalog()
    local tags={}
    for i=1,5000 do tags[i]=("tag-%04d"):format(i) end
    c:ingest({item("many",{tags=tags})})
    local w=widget(c,files(c))
    w:push("tags")
    local _,rows,page,pages=w:tags()
    eq(page,1)
    assert(#rows<=w.capacity and pages>100)
    w:turn(4)
    display.paint(w)
    display.tap(w,"Search tags")
    display.type(w,"4999")
    eq(w.model.page,1)
    eq(w.model.pages,1)
    display.tap(w,"#tag-4999")
    eq(w.view.tag,"tag-4999")
    w:push("tags")
    eq(w.tagQuery,nil)
    c:ingest({item("another",{tags={"existing"},saved_at="2026-01-01T04:30:01Z"})})
    c.config:set("library","preview_limit",1)
    w:setView({location="new"})
    display.paint(w)
    display.tap(w,"A day another","hold")
    display.tap(w,"Edit tags")
    assert(w.model.pages>100 and #w.model.rows<=w.capacity)
    display.tap(w,"Search tags")
    display.type(w,"4999")
    eq(#w.model.rows,1)
    display.tapCheckbox(w,"#tag-4999",false)
    eq(table.concat(c:detail("another").tags,","),"existing,tag-4999")
    eq(w.tagQuery,"4999")
    display.tap(w,"Clear")
    eq(w.model.page,1)
    eq(w.model.rows[1].title,"#existing")
    eq(w.model.rows[1].checked,true)
    display.tap(w,"Search tags")
    display.type(w,"no-such-tag")
    display.find("No matching tags")
    display.tap(w,"Clear")
    assert(w.model.pages>100)
    c:close()
end)

test("manual sync on tap, details on hold, configurable row swipes and optional resume",function()
    local c=catalog()
    local f=files(c)
    local doc=item("action",{html_content="Text"})
    c:ingest({doc,item("other")})
    assert(f:save(doc))
    c:capture(f:readable(doc.id),nil,0.2)
    local calls={}
    local w=widget(c,f,{hasToken=function()return true end,start=function(_,_,kind,ids)
        calls[#calls+1]={kind,ids}
    end})
    eq(#calls,0)
    display.tap(w,"Sync","hold")
    eq(w.mode,"sync")
    eq(#calls,0)
    w:onBack() display.paint(w)
    display.tap(w,"Sync")
    eq(#calls,1)
    eq(calls[1][1],"sync")
    w:push("readingSettings")
    display.paint(w)
    display.tapCheckbox(w,"Continue reading",true)
    display.tap(w,"Swipe left")
    display.tapCheckbox(w,"Archive",false)
    display.tap(w,"Swipe right")
    display.tapCheckbox(w,"Download",false)
    w:home()
    display.paint(w)
    assert(not w.resumeDoc)
    local function swipe(title,dir)
        local box=display.find(title)
        w:onSwipe(nil,{direction=dir,pos={x=box.x,y=box.y+1}})
        display.paint(w)
    end
    swipe("A day other","east")
    eq(calls[2][1],"download")
    eq(calls[2][2][1],"other")
    swipe("A day action","west")
    eq(c:detail("action").location,"archive")
    display.tap(w,"Undo")
    eq(c:detail("action").location,"new")
    eq(c.config.reading.swipe_left,"archive")
    c:close()
end)
