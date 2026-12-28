local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget,display=helpers.sync,helpers.listed,helpers.widget,helpers.display

local function feed(id,overrides)
    local d=item(id,overrides)
    d.location="feed"
    return d
end

test("Feed is opt-in and keeps the meaning of saved locations",function()
    local Sources=require("kowise/sources")
    eq(Sources.fromList({"inbox","later","archive","shortlist"}),nil)
    eq(Sources.selected().feed,nil)
    eq(Sources.fromList({"feed"}),"feed")
    eq(Sources.fromList({"feed","inbox"}),"new,feed")
    eq(Sources.fromList({"inbox","later","archive","shortlist","feed"}),"new,later,archive,shortlist,feed")
    eq(table.concat(Sources.list(Sources.selected("new,feed")),","),"inbox,feed")
    eq(catalog().config.source,"new")
end)

test("Feed previews and downloads stay within their limits and load further batches on request",function()
    local c=catalog()
    local f=files(c)
    c.config:set("library","locations",{"feed"})
    c.config:set("library","preview_limit",4)
    c.config:set("downloads","per_sync",2)
    local lists,bodies=0,0
    local function api(q)
        if q.op=="list" then
            lists=lists+1
            eq(q.location,"feed")
            assert(q.page_size<=4)
            local rows={}
            local first=q.cursor and 5 or 1
            for i=first,first+3 do rows[#rows+1]=feed("f"..i,{saved_at="2025-03-0"..(9-i).."T04:30:01Z"}) end
            return listed(rows,"next-"..first)
        end
        eq(q.op,"body")
        bodies=bodies+1
        return listed({feed(q.id,{html_content="<p>Body</p>"})})
    end
    local outcome=sync(c,api,{files=f,limit=2})
    eq(outcome.error,nil)
    eq(outcome.ready,2)
    eq(lists,1)
    eq(bodies,2)
    eq(c:page({location="feed"}).count,4)
    eq(c:page({location="feed",ready=true}).count,2)
    assert(f:readable("f1") and f:readable("f2") and not f:readable("f3"))
    eq(c:page({location="all"}).count,0)
    assert(c:batchState().more)
    eq(sync(c,api,{next_batch=true}).error,nil)
    eq(c:page({location="feed"}).count,4)
    eq(c:page({location="feed",sort="saved"}).rows[1].id,"f5")
    c:close()
end)

test("Inbox and Feed share one preview limit but stay in separate views",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox","feed"})
    c.config:set("library","preview_limit",4)
    local outcome=sync(c,function(q)
        local rows={}
        for i=1,q.page_size do rows[i]=item(q.location..i,{location=q.location}) end
        return listed(rows,"more")
    end)
    eq(outcome.error,nil)
    eq(c:page({location="new"}).count,2)
    eq(c:page({location="feed"}).count,2)
    eq(c:page({location="all"}).count,2)
    eq(files(c):counts("active").total,4)
    eq(files(c):counts("shortlist").total,0)
    c:close()
end)

test("a full inventory or an unselected Feed never queues Feed downloads",function()
    local c=catalog()
    local f=files(c)
    c:ingest({feed("web"),item("saved")})
    c.config:set("library","locations",{"inbox","feed"})
    c.config:set("library","preview_limit",0)
    eq(f:counts("active").total,1)
    eq(f:counts("library").total,1)
    eq(c:page({location="feed"}).count,1)
    c.config:set("library","preview_limit",50)
    c.config:set("library","locations",{"inbox"})
    eq(f:counts("active").total,1)
    c:close()
end)

test("the Feed tab always sits before All, fits small screens and offers to load Feed",function()
    local c=catalog()
    sync(c,function()return listed({item("inbox")})end)
    display.w,display.h=600,800
    local started
    local w=widget(c,files(c),{hasToken=function()return true end,
        notice=function(_,s)error(s)end,start=function(_,_,kind)started=kind end})
    for _,layout in ipairs({"classic","shortlist","triage"}) do
        c.config:set("library","layout",layout)
        w:setView({location="all"})
        display.paint(w)
        eq(w.model.tabs[#w.model.tabs-1].text,"Feed")
        eq(w.model.tabs[#w.model.tabs].text,"All")
    end
    eq(#w.model.tabs,5)
    display.tap(w,"Feed")
    eq(w.view.sort,"saved")
    eq(w.model.empty,"Feed hasn’t been loaded")
    w.model.emptyTap()
    display.paint(w)
    eq(started,"source")
    eq(c.config.source,"new,feed")
    eq(#w.model.tabs,5)
    eq(w.model.tabs[4].active,true)
    display.tap(w,"Inbox")
    eq(w.view.location,"new")
    c:close()
    display.w,display.h=1264,1680
end)

test("a Feed-only library opens on Feed and All locations leaves the Feed choice alone",function()
    local c=catalog()
    c.config:set("library","locations",{"feed"})
    local w=widget(c,files(c))
    eq(w.view.location,"feed")
    w:push("sources",require("kowise/sources").selected(c.config.source))
    display.paint(w)
    display.tap(w,"☐ All locations")
    display.find("☑ Feed")
    display.tap(w,"☑ Archive")
    display.tap(w,"Apply")
    eq(c.config.source,"new,later,shortlist,feed")
    c:close()
end)

test("auto-archive moves finished Feed articles out of Feed and can be undone",function()
    local c=catalog()
    c:ingest({feed("done")})
    c.config:set("reading","auto_archive",true)
    c:finish("done")
    eq(c:detail("done").location,"archive")
    assert(c:undo())
    eq(c:detail("done").location,"feed")
    c:close()
end)
