local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed=helpers.sync,helpers.listed

test("library results filter tags and literal text and sort timestamps across UTC offsets", function()
    local c = catalog()
    c:ingest({
        item("old",{last_moved_at="2026-03-01T11:00:00Z",saved_at="2025-03-01T05:30:01.100+01:00",
            tags={abc={name="rail"},s={name="shortlist"}},title="50% off",reading_time="1 hr 2 mins"}),
        item("recent",{saved_at="2025-03-01T04:30:01.200Z",tags={"rail"},title="500 off"}),
        item("unknown",{saved_at=false,tags={"shortlist"},location="archive"}),
        item("feed",{location="feed"}), item("child",{category="highlight",parent_id="recent"}),
    })
    local page = c:page({})
    eq(page.count,3)
    eq(page.rows[1].id,"old")
    local saved = c:page({sort="saved"})
    eq(saved.rows[1].id,"recent")
    eq(saved.rows[3].id,"unknown")
    eq(c:page({sort="saved",reverse=true}).rows[3].id,"unknown")
    eq(c:page({preset="shortlist"}).count,1)
    eq(c:page({tag="rail",query="50%"}).count,1)
    eq(c:page({preset="quick"}).count,0)
    eq(c:detail("old").minutes,62)
    eq(c:page({anchor="recent",size=1}).page,2)
    eq(c:tags({location="new"},nil,1,5)[1].name,"rail")
    c:close()
end)

if os.getenv("KOWISE_STRESS") then
    test("50,000 documents on disk stay searchable and restore page by ID after restart",function()
        local c=helpers.disk()
        c.config:set("library","preview_limit",0)
        local at=os.clock()
        for batch=0,499 do
            local page={}
            for i=1,100 do
                local id=("%05d"):format(batch*100+i)
                page[i]=item(id,{title="Document "..id,tags={"reference","group"..i}})
            end
            c:ingest(page)
        end
        c:close()
        c=helpers.disk()
        collectgarbage("collect")
        local loaded=os.clock()
        local page=c:page({location="new",anchor="31207",size=5})
        eq(page.count,50000)
        eq(page.page,6242)
        eq(page.rows[2].id,"31207")
        eq(c:page({query="document 23911"}).count,1)
        eq(c:page({tag="group18"}).count,500)
        print(("\n%.2fs ingest CPU, %.3fs restore + search + filter CPU, %.1f MiB Lua heap"):format(
            loaded-at,os.clock()-loaded,collectgarbage("count")/1024))
        c.config:set("library","preview_limit",25)
        c.config:set("library","locations",{"inbox"})
        local limited_at=os.clock()
        local reads=0
        local outcome=sync(c,function(q)
            reads=reads+1
            eq(q.page_size,25)
            eq(q.cursor,nil)
            local items={}
            for i=1,25 do items[i]=item(("%05d"):format(i+20000),{tags={"travel"}}) end
            return listed(items,"much-more")
        end)
        eq(outcome.error,nil)
        eq(reads,1)
        eq(c:page({location="new",sort="title"}).count,25)
        assert(files(c):save(item("23911",{html_content="Kept offline"})))
        -- Every document has this author. Only 25 previews and one older file qualify.
        local matches=c:page({query="Jo",sort="title",reverse=true,size=5})
        eq(matches.count,26)
        eq(#matches.rows,5)
        eq(matches.rows[1].id,"23911")
        eq(#c:tags({},nil,1,5),1)
        eq(c:tagSuggestions(nil,"group18",1,10)[1].name,"group18")
        eq(files(c):counts("active").total,25)
        eq(#files(c):jobs("active",100),25)
        print(("Limited refresh + local queries in %.3fs CPU, %d request"):format(os.clock()-limited_at,reads))
        c:close()
    end)
end

test("search and In progress keep downloaded articles across preview refreshes",function()
    local c=helpers.disk()
    c.config:set("library","locations",{"inbox"})
    c.config:set("library","preview_limit",2)
    local h=helpers.machine(c)
    local f=h.files
    local d=item("search",{title="Slow railway",tags={"Photo"},notes="A train",word_count=360,
        html_content="<p>Café near the shore</p><img src='http://omitted.invalid/secret'>"})
    -- Reader can send the child note before either parent.
    c:ingest({{id="note-1",category="note",parent_id="mark-1",content="Cross reference"}})
    c:ingest({{id="mark-1",category="highlight",parent_id=d.id,content="Passage"}})
    sync(c,function()return listed({d,item("railway-preview")})end)
    eq(c:entries(d.id,1,5)[1].note,"Cross reference")
    assert(f:save(d))
    local path=f:readable(d.id)
    c:capture(path,{{text="shore",note="map",drawer="lighten",pos0="a"}},0.32)
    local both=c:page({query="railway"})
    eq(both.count,2)
    eq(both.offline,1)
    for i=1,2 do
        sync(c,function()return listed({item("new"..i),item("done",{reading_progress=1})})end)
    end
    c.config:set("sync","airplane_mode",true)
    eq(c:page({tag="Photo"}).count,0)
    for _,view in ipairs({{query="railway"},{query="photo"},{within="notes",query="train"},
        {within="notes",query="reference"},{within="notes",query="map"},{preset="continue"},
        {preset="quick",ready=true,tag="Photo"}}) do
        local page=c:page(view)
        eq(page.count,1)
        eq(page.rows[1].id,d.id)
    end
    eq(c:page({query="shore"}).count,0)
    if c:hasFTS() then
        h:start(nil,"index")
        assert(h.transferResult.complete and c.config.library.index_article_text)
        eq(f:indexPending(8),0)
        eq(c:page({within="text",query="Café near"}).count,1)
        eq(c:page({within="text",query="secret"}).count,0)
        eq(c:page({within="text",query='shore" OR "unknown'}).count,0)
        local later=item("later-search",{html_content="<p>Also near the coast.</p>"})
        c:ingest({later})
        assert(f:save(later))
        eq(c:page({within="text",query="coast"}).count,1)
    end
    assert(c:edit(d.id,"location","archive"))
    eq(c:page({location="new",query="railway"}).count,0)
    eq(c:page({preset="continue"}).count,0)
    eq(c:page({location="archive",preset="continue"}).count,1)
    assert(os.remove(path))
    assert(not f:readable(d.id))
    eq(c:page({query="railway"}).count,0)
    c:close()
end)

test("unchanged metadata skips writes and preserves pending tags and reversible archive after restart",function()
    local c=helpers.disk()
    local updated="2026-02-01T04:30:01Z"
    local rows={item("same1",{tags={"C","A","B"},updated_at=updated}),
        item("same2",{tags={"shortlist"},updated_at=updated})}
    c:ingest(rows)
    c:edit("same1","tags",{"Local"})
    c:edit("same2","location","archive")
    c:close()
    c=helpers.disk()
    local function changes() return c.db:one("SELECT total_changes() AS n").n end
    local before=changes()
    c:ingest(rows)
    eq(changes(),before)
    eq(c:detail("same1").tags[1],"Local")
    eq(c:detail("same2").location,"archive")
    eq(c:page({preset="shortlist"}).count,0)
    assert(c:undo())
    eq(c:page({preset="shortlist"}).count,1)
    eq(c:status().edits,1)
    rows[2].title="Updated"
    c:ingest({rows[2]})
    eq(c:detail("same2").title,"Updated")
    eq(c:page({tag="Local"}).count,1)
    c:close()
end)
