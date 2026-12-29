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
        local path=os.getenv("KOWISE_TMPDIR").."/stress.db"
        local c=catalog(path)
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
        c=catalog(path)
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
        eq(c:page({query="document 23911"}).count,0)
        eq(c:page({tag="travel"}).count,25)
        eq(#c:tags({},nil,1,5),1)
        eq(c:tagSuggestions(nil,"group18",1,10)[1].name,"group18")
        eq(files(c):counts("active").total,25)
        eq(#files(c):jobs("active",100),25)
        print(("Limited refresh + local queries in %.3fs CPU, %d request"):format(os.clock()-limited_at,reads))
        c:close()
    end)
end

test("optional offline text search is literal, excludes media payloads and keeps Notebook as a separate scope",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/index.db")
    local h=helpers.machine(c)
    local f=h.files
    local d=item("search",{html_content="<p>Café near the shore</p><img src='http://omitted.invalid/secret'>"})
    c:ingest({d})
    assert(f:save(d))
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
    c:capture(f:readable(d.id),{{text="shore",note="map",drawer="lighten",pos0="a"}},0.1)
    eq(c:page({within="notes",query="map"}).count,1)
    eq(c:page({within="notes",query="shore"}).count,1)
    c:close()
end)

test("child notes arriving first appear with their highlight and never enter Library",function()
    local c=catalog()
    c:ingest({{id="note-1",category="note",parent_id="mark-1",content="Cross reference"}})
    c:ingest({item("page"),{id="mark-1",category="highlight",parent_id="page",content="Passage"}})
    eq(c:page({}).count,1)
    eq(c:entries("page",1,5)[1].note,"Cross reference")
    eq(c:page({within="notes",query="reference"}).count,1)
    c:close()
end)

test("unchanged metadata skips writes and preserves pending tags and reversible archive after restart",function()
    local path=os.getenv("KOWISE_TMPDIR").."/offline-archive.db"
    local c=catalog(path)
    local updated="2026-02-01T04:30:01Z"
    local rows={item("same1",{tags={"C","A","B"},updated_at=updated}),
        item("same2",{tags={"shortlist"},updated_at=updated})}
    c:ingest(rows)
    c:edit("same1","tags",{"Local"})
    c:edit("same2","location","archive")
    c:close()
    c=catalog(path)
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
