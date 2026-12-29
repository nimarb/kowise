local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed=helpers.sync,helpers.listed

test("a v1 catalog upgrades once and keeps local edits",function()
    local migrations=require("kowise/migrations")
    local path=os.getenv("KOWISE_TMPDIR").."/upgrade.db"
    local old=require("lua-ljsqlite3/init").open(path)
    old:exec(migrations[1])
    old:exec([[
        PRAGMA user_version=1;
        INSERT INTO batches VALUES(1,'{}');
        INSERT INTO changes(id,field,wanted,state) VALUES('story','notes','"Keep me"','queued');
    ]])
    old:close()

    local c=catalog(path)
    eq(c.db:one("PRAGMA user_version").user_version,migrations.current)
    eq(c.db:one("SELECT count(*) AS n FROM batches").n,0)
    eq(c.db:one("SELECT wanted FROM changes").wanted,'"Keep me"')
    c.db:query("INSERT INTO batches(slot,section,number,snapshot) VALUES(1,'feed',1,'{}')")
    c:close()
    c=catalog(path)
    eq(c.db:one("SELECT section FROM batches").section,"feed")
    c:close()
end)

test("a newer catalog is left untouched",function()
    local sql=require("lua-ljsqlite3/init")
    local path=os.getenv("KOWISE_TMPDIR").."/future.db"
    local future=require("kowise/migrations").current+1
    local conn=sql.open(path)
    conn:exec("PRAGMA user_version="..future)
    conn:close()
    assert(not pcall(catalog,path))
    conn=sql.open(path)
    eq(tonumber(conn:rowexec("PRAGMA user_version")),future)
    conn:close()
end)

test("library excludes children and Feed and sorts by moved or saved across UTC offsets", function()
    local c = catalog()
    c:ingest({
        item("old",{last_moved_at="2026-03-01T11:00:00Z",saved_at="2025-03-01T05:30:01.100+01:00"}),
        item("recent",{saved_at="2025-03-01T04:30:01.200Z"}),
        item("unknown",{saved_at=false}),
        item("feed",{location="feed"}), item("child",{category="highlight",parent_id="recent"}),
    })
    local page = c:page({})
    eq(page.count,3)
    eq(page.rows[1].id,"old")
    local saved = c:page({sort="saved"})
    eq(saved.rows[1].id,"recent")
    eq(saved.rows[3].id,"unknown")
    eq(c:page({sort="saved",reverse=true}).rows[3].id,"unknown")
    c:close()
end)

test("search, filters, shortlist tags and saved position work together", function()
    local c=catalog()
    c:ingest({item("a",{tags={abc={name="rail"},s={name="shortlist"}},title="50% off",reading_time="1 hr 2 mins"}),
        item("b",{tags={"rail"},title="500 off"}),item("c",{tags={"shortlist"},location="archive"})})
    eq(c:page({preset="shortlist"}).count,1)
    eq(c:page({tag="rail",query="50%"}).count,1)
    eq(c:page({preset="quick"}).count,0)
    eq(c:detail("a").minutes,62)
    eq(c:page({anchor="b",size=1}).page,2)
    eq(c:tags({},nil,1,5)[1].name,"rail")
    c:close()
end)

test("offline archive is reversible after restart, survives refresh and keeps tags",function()
    local path=os.getenv("KOWISE_TMPDIR").."/offline-archive.db"
    local c=catalog(path)
    c:ingest({item("a",{tags={"shortlist"}})})
    c:edit("a","location","archive")
    c:close()
    c=catalog(path)
    c:ingest({item("a",{tags={"shortlist"}})})
    eq(c:detail("a").location,"archive")
    eq(c:page({preset="shortlist"}).count,0)
    eq(c:status().edits,1)
    c:undo()
    eq(c:page({preset="shortlist"}).count,1)
    eq(c:status().edits,0)
    c:close()
end)

test("frozen trip spans pages, survives changed tags and archive, includes no later matches",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("old",{tags={"holiday"}}),item("two",{tags={"holiday"}}),item("other")})
    local v={location="all",tag="holiday",size=1,sort="saved",reverse=true,page=2}
    c.config:saveEntry("saved_views","Flight",v)
    c:freeze(v)
    c:edit("old","location","archive")
    c:edit("old","tags",{})
    c:ingest({item("fresh",{tags={"holiday"}})})
    local saved=c.config.library.saved_views.Flight
    eq(saved.reverse,true)
    eq(saved.page,nil)
    eq(c:page(saved).count,2)
    eq(c:page({preset="trip"}).count,2)
    eq(f:counts("trip").total,2)
    eq(#f:jobs("trip",10,"old"),1)
    eq(#f:jobs("trip",10,"fresh"),0)
    c:close()
end)

test("Feed moves can be undone locally, confirmed conflicts cannot be undone by accident",function()
    local c=catalog()
    c:ingest({item("incoming",{location="feed"})})
    c:edit("incoming","location","new")
    assert(c:undo())
    eq(c:detail("incoming").location,"feed")
    eq(c:status().edits,0)
    c:edit("incoming","location","new")
    c:setChange(helpers.firstChange(c),"review","Changed remotely",'"archive"')
    eq(c:undo(),false)
    eq(c:status().edits,1)
    c:close()
end)

test("a conflict in any batch member clears Undo and leaves the other edits intact",function()
    local c=catalog()
    c:ingest({item("a"),item("b")})
    eq(c:editMany({"a","b"},"location","archive"),2)
    c:setChange({id="b",field="location"},"review","Changed remotely")
    eq(c:state("undo"),nil)
    eq(c:undo(),false)
    eq(c:detail("a").location,"archive")
    eq(c:status().edits,2)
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
    local c=catalog()
    local f=files(c)
    local d=item("search",{html_content="<p>Café near the shore</p><img src='http://omitted.invalid/secret'>"})
    c:ingest({d})
    assert(f:save(d))
    eq(c:page({query="shore"}).count,0)
    if c:hasFTS() then
        c:ensureIndex()
        c.config:set("library","index_article_text",true)
        eq(f:indexPending(8),1)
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

test("unchanged metadata leaves document and label rows untouched, including pending tags",function()
    local c=catalog()
    local rows={}
    for i=1,2 do rows[i]=item("same"..i,{tags={"C","A","B"},updated_at="2026-02-01T04:30:01Z"}) end
    c:ingest(rows)
    c:edit("same1","tags",{"Local"})
    local function changes() return c.db:one("SELECT total_changes() AS n").n end
    local before=changes()
    c:ingest(rows)
    eq(changes(),before)
    eq(c:detail("same1").tags[1],"Local")
    rows[2].title="Updated"
    c:ingest({rows[2]})
    eq(c:detail("same2").title,"Updated")
    eq(c:page({tag="Local"}).count,1)
    c:close()
end)
