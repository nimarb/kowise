local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed=helpers.sync,helpers.listed

test("library preview limit is a real API ceiling across pages with duplicate items, Feed and annotations",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox","later","archive","shortlist"})
    c.config:set("library","preview_limit",3)
    local calls=0
    local outcome=sync(c,function(q)
        calls=calls+1
        eq(q.op,"list")
        local url=require("kowise/transport").prepare(q,"test").url
        local requested=tonumber(url:match("limit=(%d+)"))
        eq(requested,3)
        if calls==1 then
            return listed({item("a"),item("feed",{location="feed"}),{id="h",category="highlight",parent_id="a"}},"b")
        elseif calls==2 then
            eq(q.cursor,"b")
            return listed({item("a"),item("b",{location="archive"})},"c")
        end
        eq(calls,3)
        eq(q.cursor,"c")
        return listed({item("c",{location="later"}),item("overflow")},"many-more")
    end)
    eq(outcome.error,nil)
    eq(calls,3)
    eq(c:page({}).count,3)
    eq(c:detail("overflow"),nil)
    eq(c:detail("feed"),nil)
    eq(#c:entries("a",1,5),1)
    eq(c:state("last_sync").boundary,nil)
    eq(c:state("last_sync").count,3)
    eq(c:state("last_sync").truncated,true)
    assert(not c:state("scan"))
    c:close()
end)

test("refresh rolls the library forward while old copies, pending edits and pins remain accessible",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox"})
    local f=files(c)
    c.config:set("library","preview_limit",2)
    sync(c,function()return listed({item("old"),item("edit")},"rest")end)
    assert(f:save(item("old",{html_content="<p>Keep this offline</p>"})))
    c:edit("edit","notes","Local only")
    local requests=0
    local outcome=sync(c,function(q)
        requests=requests+1
        if q.op=="list" then
            eq(q.cursor,nil)
            eq(q.after,nil)
            return listed({item("new-b"),item("new-a")},"rest")
        end
        eq(q.op,"body")
        assert(q.id=="new-b" or q.id=="new-a","download escaped the window: "..q.id)
        return listed({item(q.id,{html_content="New article"})})
    end,{files=f})
    eq(outcome.ready,2)
    eq(requests,3)
    eq(c:page({location="all"}).count,2)
    eq(c:page({query="old"}).count,0)
    eq(c:page({ready=true}).count,2)
    eq(c:page({preset="downloads"}).count,3)
    eq(c:page({preset="pending"}).rows[1].notes,"Local only")
    eq(f:counts("active").total,2)
    assert(f:readable("old"))
    f:pin("edit",true)
    eq(f:counts("active").total,3)
    eq(#f:jobs("active",10),1)
    eq(c:page({scope="active",preset="missing"}).rows[1].id,"edit")
    c.config:set("library","preview_limit",1)
    eq(c:page({sort="title"}).rows[1].id,"new-b")
    eq(c:page({}).count,1)
    c.config:set("library","preview_limit",0)
    eq(c:page({}).count,4)
    c:close()
end)

test("a refresh rotates the oldest download within one metadata page",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox"})
    c.config:set("library","preview_limit",4)
    c.config:set("downloads","recent_count",2)
    local f=files(c)
    local calls,bodies=0,0
    local function api(q)
        if q.op=="list" then
            calls=calls+1
            eq(q.page_size,4)
            eq(q.cursor,nil)
            local page={}
            for i=1,4 do page[i]=item(("article-%03d"):format(i)) end
            if calls>1 then page[4]=item("latest",{saved_at="2025-03-02T00:00:00Z"}) end
            return {code=200,data={count=1000000,results=page,nextPageCursor="do-not-fetch"}}
        end
        eq(q.op,"body")
        bodies=bodies+1
        return listed({item(q.id,{html_content="Body"})})
    end
    eq(sync(c,api,{files=f}).ready,2)
    local oldest=assert(f:readable("article-002"))
    eq(sync(c,api,{files=f,full=true}).ready,1)
    eq(io.open(oldest),nil)
    assert(f:readable("latest"))
    eq(calls,2)
    eq(bodies,3)
    eq(c:page({}).count,4)
    eq(f:counts("active").ready,2)
    c:close()
end)

test("one sync fills both preview lists across mixed pages and keeps the unused tail for the next batch",function()
    local path=os.getenv("KOWISE_TMPDIR").."/mixed-pages.db"
    local c=catalog(path)
    c.config:set("downloads","selection","manual")
    c.config:set("library","preview_limit",100)
    local calls={}
    helpers.transport.fetch=function(q)
        if q.op=="tags" then return listed({}) end
        eq(q.op,"list")
        local page=tonumber(q.cursor) or 1
        local rows={}
        calls[#calls+1]=q.location or tostring(page)
        for i=1,q.page_size do
            local location=q.location or (i<=22 and "new" or "feed")
            rows[i]=item(location..page.."-"..i,{location=location})
        end
        return listed(rows,page<5 and tostring(page+1) or nil)
    end
    local h=helpers.machine(c)
    h:start(nil,"sync")
    assert(h.transferResult.complete,h.transferResult.text)
    eq(c:state("paused_job"),nil)
    eq(table.concat(calls,","),"1,2,3,4,5,feed")
    eq(c:page({location="all"}).count,100)
    eq(c:page({location="feed"}).count,100)
    eq(c:detail("new5-13"),nil)
    c:close()
    c=catalog(path)
    helpers.machine(c):start(nil,"load_next")
    eq(table.concat(calls,","),"1,2,3,4,5,feed,5")
    eq(c:page({location="all"}).count,10)
    eq(c:page({location="feed"}).count,100)
    assert(c:detail("new5-13"))
    assert(not c:batchState().more)
    c:close()
end)

test("pages without any library items pause within a fixed budget and resume from disk",function()
    local path=os.getenv("KOWISE_TMPDIR").."/feed-skip.db"
    local c=catalog(path)
    c.config:set("library","locations",{"inbox","later","archive","shortlist"})
    c.config:set("library","preview_limit",2)
    local calls=0
    local outcome=sync(c,function(q)
        calls=calls+1
        assert(calls<=4,"unbounded crawl")
        return listed({item("feed-"..calls,{location="feed"})},"cursor-"..calls)
    end)
    eq(calls,4)
    assert(outcome.partial and not outcome.error)
    eq(c:state("last_sync"),nil)
    c:close()
    c=catalog(path)
    local final=sync(c,function(q)
        eq(q.cursor,"cursor-4")
        return listed({item("a"),item("b")},"endless")
    end)
    eq(final.error,nil)
    eq(c:page({}).count,2)
    eq(c:state("last_sync").boundary,nil)
    c:close()
end)

test("optional Inbox source skips Feed at the server, changed limits or sources never reuse an old cursor",function()
    local c=catalog()
    c.config:set("library","preview_limit",4)
    c.config:set("library","locations",{"inbox"})
    local first=sync(c,function(q)
        eq(q.location,"new")
        if q.cursor then return {code=0,reason="Paused"} end
        return listed({item("old-1"),item("old-2")},"inbox")
    end)
    eq(first.error,"Paused")
    eq(c:page({location="new"}).count,2)
    c.config:set("library","locations",{"later"})
    local function change(q)
        eq(q.location,"later")
        if q.cursor then return {code=0,reason="Paused"} end
        return listed({item("only-later",{location="later"})},"later")
    end
    eq(sync(c,change).error,"Paused")
    eq(c:page({location="later"}).count,1)
    c.config:set("library","preview_limit",1)
    eq(sync(c,change).error,nil)
    eq(c:state("last_sync").source,"later")
    c.config:set("library","preview_limit",0)
    local all=sync(c,function(q)
        eq(q.cursor,nil)
        eq(q.location,nil)
        eq(q.after,nil)
        return listed({item("all")})
    end)
    eq(all.error,nil)
    eq(c:page({}).count,4)
    c:close()
end)

test("filters and body selection use the last published set during a paused refresh",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox"})
    c.config:set("library","preview_limit",2)
    local f=files(c)
    sync(c,function()return listed({item("old-1",{tags={"old"}}),item("old-2",{tags={"old"}})},"end")end)
    local function api(q)
        if q.cursor then return {code=0,reason="Paused"} end
        return listed({item("fresh",{category="pdf",tags={"fresh"}})},"next")
    end
    eq(sync(c,api).error,"Paused")
    eq(#c:tags({},nil,1,5),1)
    eq(c:tags({},nil,1,5)[1].name,"old")
    local categories=c:categories({})
    eq(#categories,1)
    eq(categories[1].category,"article")
    eq(#f:jobs("active",10),2)
    eq(c:page({}).count,2)
    local res=sync(c,function(q)
        eq(q.cursor,"next")
        return listed({item("another",{category="pdf",tags={"fresh"}})},"end")
    end)
    eq(res.error,nil)
    eq(#c:tags({},nil,1,5),1)
    eq(c:tags({},nil,1,5)[1].name,"fresh")
    eq(c:categories({})[1].category,"pdf")
    c:close()
end)

test("batch navigation loads only the next capped set and keeps local history across restart",function()
    local path=os.getenv("KOWISE_TMPDIR").."/batches.db"
    local c=catalog(path)
    c.config:set("library","locations",{"inbox"})
    c.config:set("library","preview_limit",2)
    sync(c,function()return listed({item("a"),item("b")},"page-2")end)
    c:edit("a","notes","stay local")
    local requests=0
    local result=sync(c,function(q)
        requests=requests+1
        eq(q.op,"list")
        eq(q.page_size,2)
        eq(q.cursor,"page-2")
        eq(q.location,"new")
        return listed({item("c"),item("d")},"page-3")
    end,{next_batch=true,files=files(c),send=true})
    eq(result.error,nil)
    eq(c:page({}).rows[1].id,"c")
    eq(requests,1)
    c:close()
    c=catalog(path)
    result=sync(c,function(q)
        eq(q.cursor,"page-3")
        return listed({item("e")})
    end,{next_batch=true})
    eq(result.error,nil)
    eq(c:page({}).count,1)
    assert(not c:batchState().more)
    c.config:set("sync","airplane_mode",true)
    assert(c:stepBatch(-1))
    eq(c:page({}).rows[1].id,"c")
    assert(c:stepBatch(-1))
    eq(c:page({}).rows[1].id,"a")
    assert(c:stepBatch(1))
    eq(c:page({}).rows[1].id,"c")
    eq(c:detail("a").notes,"stay local")
    sync(c,function(q)
        eq(q.cursor,nil)
        return listed({item("fresh")})
    end)
    eq(c:page({}).rows[1].id,"fresh")
    eq(c:stepBatch(-1),false)
    eq(c:stepBatch(1),false)
    eq(c:detail("a").notes,"stay local")
    c:close()
end)

test("oversized page, continuation across interruption, and expiration keep the published batch",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox"})
    c.config:set("library","preview_limit",2)
    local function page(q)
        eq(q.cursor,nil)
        return listed({item("a"),item("b"),item("c")},"later")
    end
    sync(c,page)
    local r=sync(c,function(q)
        if q.cursor then return {code=0,reason="Paused"} end
        return page(q)
    end,{next_batch=true})
    eq(r.error,"Paused")
    eq(c:page({}).rows[1].id,"a")
    eq(c:stepBatch(-1),false)
    sync(c,function(q)
        eq(q.cursor,"later")
        eq(q.page_size,1)
        return listed({item("d")},"expired")
    end)
    eq(c:page({}).rows[1].id,"c")
    eq(c:page({}).count,2)
    r=sync(c,function()return {code=410}end,{next_batch=true})
    assert(r.error:find("expired"))
    eq(c:page({}).rows[1].id,"c")
    assert(not c:batchState().more)
    c:close()
end)

test("adding Later or Feed needs confirmation and loads only metadata when online",function()
    for _,location in ipairs({"later","feed"}) do
        local c=catalog(os.getenv("KOWISE_TMPDIR").."/source-"..location..".db")
        c.config:set("library","locations",{"inbox"})
        c.config:set("sync","local_changes",true)
        sync(c,function()return listed({item("a")})end)
        c:edit("a","notes","unsent")
        local h=helpers.machine(c)
        local approve
        function h:confirm(_,fn)approve=fn end
        local calls={}
        helpers.transport.fetch=function(q)
            eq(q.op,"list")
            calls[#calls+1]=q.location
            if q.location=="new" then return listed({item("a")}) end
            eq(q.location,location)
            return listed({item(location,{location=location})})
        end
        local w=helpers.widget(c,h.files,h)
        h.browser=w
        w:setView({location=location})
        w.model.emptyTap()
        eq(#calls,0)
        eq(c.config.source,"new")
        approve()
        eq(c.config.source,"new,"..location)
        eq(c:page({location=location}).rows[1].id,location)
        eq(c:status().edits,1)
        local count=#calls
        c.config:set("sync","airplane_mode",true)
        h:start(w,"source")
        eq(#calls,count)
        c:close()
    end
end)

test("Later and Archive share one limit and resume independent cursors after restart",function()
    local path=os.getenv("KOWISE_TMPDIR").."/both.db"
    local c=catalog(path)
    c.config:set("library","preview_limit",5)
    c.config:set("library","locations",{"archive","later"})
    local requests=0
    local function api(q)
        requests=requests+1
        eq(q.op,"list")
        if requests==1 then
            eq(q.location,"later")
            eq(q.page_size,3)
        elseif requests==2 then
            eq(q.location,"archive")
            eq(q.page_size,2)
            return {code=0,reason="Paused"}
        elseif requests==3 then
            eq(q.location,"archive")
            eq(q.cursor,nil)
        else
            eq(q.cursor,"more-"..q.location)
        end
        local rows={}
        for i=1,q.page_size do
            rows[i]=item(q.location..requests.."-"..i,{location=q.location})
        end
        return listed(rows,not q.cursor and "more-"..q.location or nil)
    end
    eq(sync(c,api).error,"Paused")
    c:close()
    c=catalog(path)
    eq(sync(c,api).error,nil)
    eq(c:page({location="later"}).count,3)
    eq(c:page({location="archive"}).count,2)
    eq(c:page({}).count,5)
    eq(requests,3)
    c:close()
    c=catalog(path)
    eq(sync(c,api,{next_batch=true}).error,nil)
    eq(c:page({}).count,5)
    eq(requests,5)
    assert(not c:batchState().more)
    assert(c:stepBatch(-1))
    assert(not c:state("scan"))
    eq(c:page({location="later"}).rows[1].id,"later1-1")
    assert(c:stepBatch(1))
    eq(c:page({location="archive"}).rows[1].id,"archive5-1")
    c:close()
end)

test("unused location slots roll over and a one-item limit rotates between sources",function()
    local c=catalog()
    c.config:set("library","locations",{"later","archive"})
    c.config:set("library","preview_limit",4)
    local n=0
    local function api(q)
        n=n+1
        if n==1 then
            eq(q.page_size,2)
            return listed({item("wrong"),item("feed",{location="feed"})})
        end
        eq(q.page_size,4)
        eq(q.location,"archive")
        local rows={}
        for i=1,4 do rows[i]=item("archive"..i,{location="archive"}) end
        return listed(rows)
    end
    eq(sync(c,api).error,nil)
    eq(n,2)
    eq(c:page({}).count,4)
    eq(c:detail("wrong"),nil)
    c.config:set("library","preview_limit",1)
    local function overfull(q)
        local k=q.location
        return listed({item(k.."1",{location=k}),item(k.."2",{location=k})})
    end
    for i,id in ipairs({"later1","archive1","later2","archive2"}) do
        eq(sync(c,overfull,{next_batch=i>1}).error,nil)
        eq(c:page({}).count,1)
        eq(c:page({}).rows[1].id,id)
    end
    assert(not c:batchState().more)
    c:close()
end)

test("Later and Archive have independent download limits",function()
    local c=catalog()
    c.config:set("library","locations",{"later","archive"})
    c.config:set("library","preview_limit",8)
    c.config:set("downloads","recent_count",2)
    c.config:set("downloads","archived_count",1)
    local f=files(c)
    local transport=require("kowise/transport")
    local lists,bodies,docs={},{},{}
    local function api(q)
        local url=assert(transport.prepare(q,"offline-test")).url
        if q.op=="list" then
            assert(not url:find("withHtmlContent",1,true))
            assert(url:find("location="..q.location,1,true))
            eq(q.page_size,4)
            eq(q.cursor,nil)
            lists[#lists+1]=q.location
            local page={}
            for i=1,4 do
                local id=q.location..i
                docs[id]=item(id,{location=q.location})
                page[i]=docs[id]
            end
            return listed(page,"more")
        end
        eq(q.op,"body")
        assert(url:find("withHtmlContent=true",1,true))
        local d=assert(docs[q.id])
        bodies[#bodies+1]=d.id
        return listed({item(d.id,{location=d.location,html_content="Readable text"})})
    end
    eq(sync(c,api,{files=f,scope="manual"}).ready,0)
    eq(table.concat(lists,","),"later,archive")
    eq(#bodies,0)
    eq(c:page({location="all"}).count,8)
    eq(f:counts("active").total,2)
    eq(f:counts("library").total,3)
    eq(sync(c,api,{files=f,phase="files"}).ready,2)
    eq(table.concat(bodies,","),"later1,later2")
    eq(sync(c,api,{files=f,phase="files",scope="library"}).ready,1)
    eq(table.concat(bodies,","),"later1,later2,archive1")
    eq(#lists,2)
    eq(f:counts("library").ready,3)
    c:close()
end)
