local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget=helpers.sync,helpers.listed,helpers.widget

local function feed(id,overrides)
    local d=item(id,overrides)
    d.location="feed"
    return d
end

test("Read mode keeps Feed downloads within the preview and recent article limits",function()
    local c=catalog()
    local f=files(c)
    c.config:set("library","feed_mode","read")
    c:ingest({item("saved"),feed("web")})
    c.config:set("library","locations",{"inbox","feed"})
    c.config:set("library","preview_limit",0)
    eq(f:counts("active").total,1)
    eq(f:jobs("active",10)[1].id,"saved")
    c.config:set("library","preview_limit",4)
    c.config:set("library","locations",{"inbox"})
    eq(f:counts("active").total,1)
    eq(f:jobs("active",10)[1].id,"saved")

    c.config:set("library","locations",{"feed"})
    c.config:set("downloads","recent_count",2)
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
    local outcome=sync(c,api,{files=f})
    eq(outcome.error,nil)
    eq(outcome.ready,2)
    eq(lists,1)
    eq(bodies,2)
    eq(c:page({location="feed"}).count,4)
    eq(c:page({location="feed",ready=true}).count,2)
    assert(f:readable("f1") and f:readable("f2") and not f:readable("f3"))
    eq(c:page({location="all"}).count,0)
    assert(c:batchState("feed").more)
    eq(sync(c,api,{next_batch=true,plan={phase="preview",section="feed"}}).error,nil)
    eq(c:page({location="feed"}).count,4)
    eq(c:page({location="feed",sort="saved"}).rows[1].id,"f5")
    c:close()
end)

test("Library and Feed each get the full limit and turn pages independently",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/feed-pages.db")
    c.config:set("library","preview_limit",3)
    c.config:set("library","locations",{"inbox","later","archive","shortlist","feed"})
    local calls={}
    helpers.transport.fetch=function(q)
        eq(q.op,"list")
        eq(q.page_size,3)
        local key=q.cursor or q.location or "library"
        calls[#calls+1]=key
        local rows={}
        for i=1,3 do rows[i]=item(key..i,{location=q.location}) end
        return listed(rows,not q.cursor and key.."-next")
    end
    eq(sync(c,helpers.transport.fetch).error,nil)
    eq(c:page({location="all"}).count,3)
    eq(c:page({location="feed"}).count,3)
    local h=helpers.machine(c)
    local w=widget(c,h.files,h)
    h.browser=w
    w:setView({location="feed"})
    w:stepBatch(1)
    eq(c:batchState("feed").number,2)
    eq(c:batchState("library").number,1)
    w:setView({location="new"})
    w:stepBatch(1)
    eq(c:batchState("library").number,2)
    c.config:set("sync","airplane_mode",true)
    w:setView({location="feed"})
    w:stepBatch(-1)
    eq(c:batchState("feed").number,1)
    w:stepBatch(1)
    eq(c:batchState("feed").number,2)
    eq(c:batchState("library").number,2)
    eq(table.concat(calls,","),"library,feed,feed-next,library-next")
    c:close()
end)

test("Read reuses one Feed download while Triage offers actions and reversible moves",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/feed-read.db")
    c.config:set("library","locations",{"feed"})
    sync(c,function()return listed({feed("story")})end)
    local h=helpers.machine(c)
    c.config:set("library","feed_mode","read")
    local w=widget(c,h.files,h)
    h.browser=w
    local requests,opens=0,0
    helpers.transport.fetch=function(q)
        eq(q.op,"body")
        requests=requests+1
        return listed({feed(q.id,{html_content="<p>Read now</p>"})})
    end
    function h:open(path)
        eq(path,self.files:readable("story"))
        opens=opens+1
    end
    w:tapArticle(c:detail("story"))
    eq(opens,1)
    w:tapArticle(c:detail("story"))
    eq(opens,2)
    eq(requests,1)
    local path=assert(h.files:readable("story"))
    c.config:set("library","feed_mode","triage")
    w:tapArticle(c:detail("story"))
    eq(opens,2)
    eq(requests,1)
    eq(w.mode,"detail")
    eq(w.selected,"story")
    for _,location in ipairs({"new","later","archive"}) do
        w:move(c:detail("story"),location)
        eq(c:page({location=location}).rows[1].id,"story")
        eq(c:status().waiting,1)
        assert(c:undo())
        eq(c:detail("story").location,"feed")
        eq(h.files:readable("story"),path)
        eq(c:status().edits,0)
    end
    c:close()
end)

test("Seen toggles in Feed and Inbox survive restart, refresh and Undo independently of moves",function()
    local json=require("dkjson")
    local path=os.getenv("KOWISE_TMPDIR").."/feed-seen.db"
    local c=catalog(path)
    c.config:set("library","locations",{"feed"})
    local article=feed("story",{first_opened_at=json.null,last_opened_at=json.null,reading_progress=0.4})
    sync(c,function()return listed({article})end)
    assert(c:edit(article.id,"seen",true))
    eq(c:detail(article.id).seen,true)
    eq(c:detail(article.id).last_read,nil)
    eq(c:detail(article.id).fraction,0.4)
    eq(c:status().waiting,1)
    c:close()
    c=catalog(path)
    c:ingest({article})
    eq(c:detail(article.id).seen,true)
    assert(c:edit(article.id,"location","new"))
    eq(c:status().edits,2)
    assert(c:edit(article.id,"seen",false))
    eq(c:detail(article.id).seen,false)
    eq(c:status().edits,1)
    assert(c:undo())
    eq(c:detail(article.id).seen,true)
    eq(c:detail(article.id).location,"new")
    eq(c:status().edits,2)
    c:close()
end)
