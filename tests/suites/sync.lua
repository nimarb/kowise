local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget,display=helpers.sync,helpers.listed,helpers.widget,helpers.display

test("unlimited pages checkpoint atomically, restart follows the cursor, never purges",function()
    local path=os.getenv("KOWISE_TMPDIR").."/unlimited-pages.db"
    local c=catalog(path)
    c.config:set("library","preview_limit",0)
    c:ingest({item("old")})
    local outcome=sync(c,function(q)
        if q.cursor then return {code=429,reason="rate limit"} end
        return listed({item("first")},"page-2")
    end)
    eq(outcome.error,"rate limit")
    eq(c:state("scan").cursor,"page-2")
    eq(c:state("last_sync"),nil)
    c:close()
    c=catalog(path)
    sync(c,function(q)
        eq(q.cursor,"page-2")
        return listed({item("second")})
    end)
    eq(c:page({}).count,3)
    local last=c:state("last_sync")
    assert(last.audit and not c:state("scan"))
    last.boundary,last.audit="2026-03-01T04:30:01Z",os.time()-604801
    c:saveState("last_sync",last)
    sync(c,function(q)
        eq(q.after,nil)
        return listed({item("first")})
    end)
    assert(c:state("last_sync").audit>last.audit)
    c:close()
end)

test("conflicting move waits for review while an unrelated tag addition merges",function()
    local c=catalog()
    c:ingest({item("a",{tags={"old"}})})
    c:edit("a","location","archive")
    c:edit("a","tags",{"rail"})
    local server=item("a",{tags={"old","travel"},location="later"})
    local function api(q)
        if q.op=="patch" then
            assert(q.body.tags and not q.body.location)
            server.tags=q.body.tags
            return {code=200}
        end
        return listed({server})
    end
    local outcome=sync(c,api,{send=true})
    eq(outcome.sent,1)
    eq(table.concat(server.tags,","),"rail,travel")
    eq(c:status().edits,1)
    eq(helpers.firstChange(c).state,"review")
    eq(c:detail("a").location,"archive")
    c:resolve("a","location",false)
    eq(c:detail("a").location,"later")
    c:close()
end)

test("an unlimited dense library uses a resumable body pass that never advances inventory",function()
    local c=catalog()
    c.config:set("library","preview_limit",0)
    c.config:set("downloads","recent_count",0)
    local f=files(c)
    local docs={}
    for i=1,15 do docs[i]=item("dense-"..i,{html_content="Text"}) end
    c:ingest(docs)
    local pause=true
    local function api(q)
        eq(q.op,"batch")
        eq(q.location,"new")
        if q.cursor=="5" and pause then return {code=0,reason="Paused"} end
        local start=tonumber(q.cursor) or 0
        local page={}
        for i=start+1,start+5 do page[#page+1]=docs[i] end
        return listed(page,start<10 and tostring(start+5) or nil)
    end
    local o={phase="files",files=f,scope="active"}
    eq(sync(c,api,o).error,"Paused")
    eq(f:counts("active").ready,5)
    pause=false
    eq(sync(c,api,o).ready,10)
    eq(c:state("last_sync"),nil)
    c:close()
end)

test("requests bind credentials to Reader and verify TLS identity and media destinations",function()
    local t=require("kowise/transport")
    assert(t.matches("readwise.io",{"readwise.io"}))
    assert(t.matches("a.site.test",{"*.site.test"}))
    assert(not t.matches("readwise.io",{"*.readwise.io","readwise.io.bad"}))
    assert(not t.matches("a.b.site.test",{"*.site.test"}))
    assert(not t.public("10.0.0.1") and not t.public("127.0.0.1") and not t.public("169.254.169.254"))
    assert(t.public("1.1.1.1"))
    local r=t.prepare({op="list",cursor="a&b",after="2026-01-03T11:01:00+00:00"},"secret")
    assert(r.url:find("pageCursor=a%26b",1,true))
    eq(r.headers.Authorization,"Token secret")
    eq(t.prepare({op="image",url="https://cdn.example/a"},"secret").headers.Authorization,nil)
    assert(not t.prepare({op="raw",url="https://readwise.io@bad.example/x"},"secret"))
    assert(not t.prepare({op="image",url="http://example.org/a"},"secret"))
    assert(not t.prepare({op="patch",id="../anything",body={}},"secret"))
    eq(t.date("Thu, 01 Jan 1970 00:00:02 GMT"),2)
end)

test("notebook captures only managed highlights, retries cannot create a duplicate",function()
    local c=catalog()
    local f=files(c)
    local d=item("h",{html_content="<p>Great idea</p>"})
    c:ingest({d})
    assert(f:save(d))
    local marks={{datetime="today",text="Great idea",note="my note",drawer="lighten",pos0="a",pos1="b"},{text="bookmark"}}
    local path=f:readable("h")
    c:capture("/unrelated",marks,0.2)
    eq(#c:entries("h",1,5),0)
    c:capture(path,marks,0.3)
    c:capture(path,marks,0.4)
    eq(c:detail("h").fraction,0.4)
    eq(#c:entries("h",1,5),1)
    local calls=0
    local function api(q)
        eq(q.op,"highlight")
        eq(q.body.notes,nil)
        eq(q.body.parent_id,"h")
        calls=calls+1
        return {code=0,reason="Lost response"}
    end
    for _=1,2 do sync(c,api,{phase="changes",export=true}) end
    eq(calls,1)
    eq(c:entries("h",1,5)[1].status,"review")
    c:close()
end)

test("request budget survives restart, observes server cooldown, closes DB before work and decodes in parent",function()
    local Runner=require("kowise/runner")
    local path=os.getenv("KOWISE_TMPDIR").."/throttle.db"
    local c=catalog(path)
    local now,tries=5000,0
    local function run(q,wait)
        eq(c.db.conn,nil)
        now=now+wait
        tries=tries+1
        if tries==22 then return {code=429,retry=91} end
        return {code=200,body='{"results":[],"nextPageCursor":null}'}
    end
    local function make()return Runner.new(c,run,function()return now end)end
    local r=make()
    for _=1,20 do eq(#r({op="list"}).data.results,0) end
    eq(now,5000)
    c:close()
    c=catalog(path)
    r=make()
    eq(r({op="body"}).code,200)
    assert(now>=5060)
    eq(r({op="patch"}).code,429)
    eq(make()({op="get"}).code,429)
    eq(tries,22)
    now=now+92
    eq(r({op="get"}).code,200)
    c:close()
end)

test("stale preflight and ambiguous highlight match never overwrite server data",function()
    local c=catalog()
    local f=files(c)
    local d=item("guard",{updated_at="2026-03-01T04:30:01Z",html_content="A sentence."})
    c:ingest({d})
    c:edit(d.id,"location","archive")
    local function stale(q)
        eq(q.op,"get")
        return listed({item("guard",{updated_at="2025-03-01T04:30:01Z"})})
    end
    sync(c,stale,{phase="changes",send=true})
    eq(helpers.firstChange(c).state,"review")
    assert(f:save(d))
    c:capture(f:readable(d.id),{{text="A sentence.",note="Do not clobber",drawer="lighten",pos0="a"}},0.1)
    local function duplicate(q)
        if q.op=="highlight" then return {code=200,data={id="existing"}} end
        eq(q.op,"get")
        return listed({{category="highlight",parent_id=d.id,id="existing",notes=""}})
    end
    sync(c,duplicate,{phase="changes",export=true})
    eq(c:entries(d.id,1,5)[1].status,"review")
    c:close()
end)

test("Download now targets only one body without refreshing, posting pending edits or changing scope",function()
    local h=dofile("kowise.koplugin/main.lua"):new{ui={menu={registerToMainMenu=function()end}}}
    function h:notice(text) self.last=text end
    function h:token()return "specific-test-token" end
    h:onOpenKowise()
    local c=h.catalog
    c:ingest({item("specific"),item("also")})
    c:edit("also","location","archive")
    local requests={}
    helpers.transport.fetch=function(q)
        requests[#requests+1]=q.op.."/"..tostring(q.id)
        return listed({item("specific",{html_content="<p>Read now</p>"})})
    end
    h.browser:push("detail","specific")
    display.paint(h.browser)
    display.tap(h.browser,"Download now")
    eq(table.concat(requests,","),"body/specific")
    eq(c:detail("specific").state,"ready")
    eq(c:detail("also").pending,1)
    c:close()
end)

test("malformed metadata never advances an inventory watermark, calendar values are validated",function()
    local c=catalog()
    local last={boundary="2026-01-01T10:00:00Z",time=100,audit=os.time()}
    c.config:set("library","preview_limit",0)
    c:saveState("last_sync",last)
    local outcome=sync(c,function(q)
        eq(q.after,last.boundary)
        return listed({item("first"),{title="No ID"}})
    end)
    assert(outcome.error)
    eq(c:state("last_sync").boundary,last.boundary)
    eq(c:page({}).count,0)
    local time=require("kowise/time")
    eq(time.parse("2025-02-29"),nil)
    eq(time.parse("2026-05-01T12:61:00Z"),nil)
    eq(time.parse("2026-05-01T12:15:00+60:00"),nil)
    eq(time.parse("2024-02-29T05:30:00+05:30"),time.parse("2024-02-29"))
    c:close()
end)

test("highlight notes require the exact passage on preflight and after sending",function()
    for _,mode in ipairs({"missing","different","same","changed"}) do
        local c=catalog()
        local f=files(c)
        local d=item("mark-"..mode,{html_content="Exact passage"})
        c:ingest({d})
        assert(f:save(d))
        local mark={text="Exact passage",note="Local note",drawer="lighten",pos0="x",pos1="y"}
        c:capture(f:readable(d.id),{mark},0.1)
        local note,patches="",0
        local r=sync(c,function(q)
            if q.op=="highlight" then return {code=201,data={id="created"}} end
            if q.op=="patch" then
                patches=patches+1
                note=q.body.notes
                return {code=200}
            end
            local row={id="created",parent_id=d.id,category="highlight",notes=note}
            if mode~="missing" then row.content=(mode=="same" or mode=="changed" and patches==0) and mark.text or "Different" end
            return listed({row})
        end,{phase="changes",export=true})
        eq(patches,(mode=="same" or mode=="changed") and 1 or 0)
        eq(r.sent,mode=="same" and 1 or 0)
        local entry=c:entries(d.id,1,5)[1]
        eq(entry.status,mode=="same" and "sent" or "review")
        eq(entry.note,"Local note")
        c:close()
    end
end)

test("Pending pages reach every change and highlight, uploads have independent limits",function()
    local c=catalog()
    local f=files(c)
    local d=item("bookmarks",{html_content="test"})
    c:ingest({d})
    f:save(d)
    local marks={}
    for i=1,130 do
        local id=tostring(i)
        c:ingest({item(id)})
        c:edit(id,"location","archive")
        marks[i]={text="Point "..i,drawer="lighten",pos0=id}
    end
    c:capture(f:readable(d.id),marks,0.2)
    c.config:set("library","preview_limit",0)
    c.config:set("sync","local_changes",false)
    local w=widget(c,f)
    w:setView({location="archive"})
    display.paint(w)
    local page="Page 1 / "..w.model.pages.." (130 articles / 0 DL'd / "
    display.find(page.."0 pending)")
    c.config:set("sync","local_changes",true)
    w:rebuild() display.paint(w)
    display.find(page.."260 pending)")
    display.tap(w,"Sync","hold")
    display.tap(w,"Unsynced Changes")
    local count=0
    repeat
        count=count+#w.model.rows
        if w.model.page==w.model.pages then break end
        w:turn(1)
    until false
    eq(count,260)
    local gets,creates=0,0
    local r=sync(c,function(q)
        if q.op=="highlight" then creates=creates+1 return {code=200,data={id="match"}} end
        eq(q.op,"get")
        gets=gets+1
        return listed({item(q.id,{location="archive"})})
    end,{phase="changes",send=true,export=true})
    eq(r.sent,10)
    eq(gets,10)
    eq(creates,5)
    eq(c:status().edits,120)
    c:close()
end)

test("transport rejects placeholder credentials and malformed media hosts",function()
    local t=helpers.transport
    for _,token in ipairs({"YOUR_READWISE_ACCESS_TOKEN","abc\r\n","",string.rep("a",513)}) do
        assert(not t.prepare({op="list"},token))
    end
    for _,host in ipairs({".example.org","test..example.org","-test.example.org",
        "test-.example.org",string.rep("x",64)..".example.org"}) do
        assert(not t.prepare({op="image",url="https://"..host.."/file"},"test"))
    end
    assert(not t.prepare({op="raw",url="https://cdn.example/"..string.rep("x",16384)},"test"))
    local meta=dofile("kowise.koplugin/_meta.lua")
    eq(t.prepare({op="list"},"test").headers["User-Agent"],"Kowise/"..meta.version)
end)

test("Seen sync sends booleans and verifies Reader timestamps without changing progress",function()
    local json=require("dkjson")
    local opened="2026-03-01T04:30:01Z"
    for _,seen in ipairs({false,true}) do
        local c=catalog()
        local stamp=seen and opened or json.null
        local server=item("story",{location="feed",first_opened_at=stamp,last_opened_at=stamp,reading_progress=0.6})
        c:ingest({server})
        eq(c:detail(server.id).seen,seen)
        assert(c:edit(server.id,"seen",not seen))
        eq(c:detail(server.id).seen,not seen)
        eq(#c:pendingEdits(false,true,10),0)
        local calls={}
        local result=sync(c,function(q)
            calls[#calls+1]=q.op
            if q.op=="get" then return listed({server}) end
            eq(q.op,"patch")
            eq(q.id,server.id)
            eq(helpers.transport.prepare(q,"dummy").body,'{"seen":'..tostring(not seen)..'}')
            server.first_opened_at=seen and json.null or opened
            server.last_opened_at=server.first_opened_at
            return {code=200}
        end,{phase="changes",send=true})
        eq(table.concat(calls,","),"get,patch,get")
        eq(result.sent,1)
        eq(c:status().edits,0)
        eq(c:detail(server.id).remote.seen,not seen)
        eq(c:detail(server.id).fraction,0.6)
        c:close()
    end
end)

test("Missing Reader timestamps cannot silently confirm an unseen edit",function()
    local c=catalog()
    c:ingest({item("old",{last_opened_at="2026-03-01T04:30:01Z"})})
    assert(c:edit("old","seen",false))
    local result=sync(c,function(q)
        eq(q.op,"get")
        return listed({item("old")})
    end,{phase="changes",send=true})
    eq(result.sent,0)
    eq(c:status().review,1)
    eq(c:undo(),false)
    c:close()
end)
