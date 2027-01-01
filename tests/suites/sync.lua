local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed=helpers.sync,helpers.listed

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

test("one document check, PATCH and readback isolate conflicts and verify each changed field",function()
    local json=require("dkjson")
    local c=catalog()
    local d=item("combined",{tags={"old"},notes="original",first_opened_at="2026-03-01T04:30:01Z"})
    c:ingest({d})
    c:edit(d.id,"location","archive")
    c:edit(d.id,"tags",{"kindle"})
    c:edit(d.id,"notes","local")
    c:edit(d.id,"seen",false)
    d.notes="phone"
    d.tags={"old","phone"}
    local calls={}
    local r=sync(c,function(q)
        calls[#calls+1]=q.op
        eq(q.id,d.id)
        if q.op=="get" then return listed({d}) end
        eq(q.op,"patch")
        eq(q.body.notes,nil)
        eq(q.body.seen,false)
        eq(q.body.location,"archive")
        eq(table.concat(q.body.tags,","),"kindle,phone")
        d.tags=q.body.tags
        d.first_opened_at,d.last_opened_at=json.null,json.null
        d.location="later"
        return {code=200}
    end,{phase="changes",send=true})
    eq(table.concat(calls,","),"get,patch,get")
    eq(r.sent,2)
    eq(c:status().review,2)
    eq(c:status().waiting,0)
    eq(c:change(d.id,"notes").observed,'"phone"')
    eq(c:change(d.id,"location").observed,'"later"')
    c:close()
end)

test("a lost grouped response is reconciled field by field without replay",function()
    local c=catalog()
    local d=item("lost")
    c:ingest({d})
    c:edit(d.id,"notes","Kindle")
    c:edit(d.id,"location","archive")
    c:edit(d.id,"tags",{"test"})
    d.tags=require("dkjson").null
    local options={phase="changes",send=true}
    local r=sync(c,function(q)
        if q.op=="get" then return listed({d}) end
        eq(q.op,"patch")
        eq(q.body.tags,nil)
        eq(q.body.notes,"Kindle")
        eq(q.body.location,"archive")
        d.location=q.body.location
        d.notes="later edit"
        return {code=0,reason="Lost response"}
    end,options)
    eq(r.error,"Lost response")
    eq(c:change(d.id,"tags").state,"review")
    eq(c:change(d.id,"location").state,"sending")
    eq(c:change(d.id,"notes").sent,'"Kindle"')
    r=sync(c,function(q)
        eq(q.op,"get")
        return listed({d})
    end,options)
    eq(r.sent,1)
    eq(c:change(d.id,"location"),nil)
    eq(c:change(d.id,"notes").state,"review")
    eq(c:status().review,2)
    c:close()
end)

test("conflicting and stale moves wait for review while independent tag edits merge",function()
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
    assert(c:resolve(helpers.firstChange(c),false))
    eq(c:detail("a").location,"later")

    local d=item("guard",{updated_at="2026-03-01T04:30:01Z"})
    c:ingest({d})
    c:edit(d.id,"location","archive")
    local function stale(q)
        eq(q.op,"get")
        return listed({item("guard",{updated_at="2025-03-01T04:30:01Z"})})
    end
    sync(c,stale,{phase="changes",send=true})
    eq(helpers.firstChange(c).state,"review")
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

local function articles(n)
    local docs={}
    for i=1,n do docs[i]=item(("article-%03d"):format(i),{html_content="Text "..i}) end
    return docs
end

test("a limited sync batches 50 downloads and resumes the final page without advancing previews",function()
    local path=os.getenv("KOWISE_TMPDIR").."/limited-bodies.db"
    local c=catalog(path)
    local docs=articles(100)
    local requests,pages=0,0
    local pause=true
    helpers.transport.fetch=function(q,token)
        requests=requests+1
        if q.op=="tags" then return listed({}) end
        if q.op=="list" then
            if q.location=="feed" then return listed({item("feed",{location="feed"})}) end
            return listed(docs,"next-preview")
        end
        eq(q.op,"batch")
        eq(q.location,"new")
        local url=helpers.transport.prepare(q,token).url
        assert(url:find("?limit=5&",1,true) and url:find("&location=new&",1,true))
        assert(url:find("withHtmlContent=true&withRawSourceUrl=true",1,true))
        local offset=tonumber(q.cursor) or 0
        eq(offset,5*pages)
        if offset==45 and pause then return {code=0,reason="Paused"} end
        pages=pages+1
        return listed({unpack(docs,offset+1,offset+5)},tostring(offset+5))
    end
    local h=helpers.machine(c)
    h:start(nil,"sync")
    assert(h.transferResult.resumable,h.transferResult.text)
    eq(h.files:counts("active").ready,45)
    c:close()
    c=catalog(path)
    h=helpers.machine(c)
    pause=false
    h:resumeTransfer()
    assert(h.transferResult.complete,h.transferResult.text)
    eq(pages,10)
    eq(requests,14) -- two preview lists, ten pages, one interruption and tags
    eq(h.files:counts("active").ready,50)
    eq(h.files:copyCount(),50)
    eq(c:window("library").streams[1].cursor,"next-preview")
    eq(c:page({location="feed"}).count,1)
    c:close()
end)

test("limited body pages stop on sparse matches, exhausted budget or oversize and finish by ID",function()
    local cases={
        {mode="sparse",pages=1,singles=14},
        {mode="budget",pages=3,singles=9},
        {mode="oversize",pages=1,singles=15},
    }
    for _,case in ipairs(cases) do
        local c=catalog()
        local f=files(c)
        local docs=articles(20)
        c.config:set("downloads","recent_count",15)
        c:ingest(docs)
        local pages,singles=0,0
        local function api(q)
            if q.op=="body" then
                singles=singles+1
                return listed({item(q.id,{html_content="Individual"})})
            end
            eq(q.op,"batch")
            pages=pages+1
            if case.mode=="oversize" then return {code=0,oversize=true} end
            local i=pages*2
            local second=case.mode=="sparse" and docs[16] or docs[i]
            return listed({docs[i-1],second,docs[17],docs[18],docs[19]},tostring(pages))
        end
        local result=sync(c,api,{phase="files",files=f})
        eq(result.error,nil)
        eq(result.ready,15)
        eq(pages,case.pages)
        eq(singles,case.singles)
        eq(f:copyCount(),15)
        assert(f:readable(docs[15].id))
        assert(not f:readable(docs[16].id))
        c:close()
    end
end)

test("queued and pinned downloads go first and small locations stay on individual requests",function()
    local c=catalog()
    local f=files(c)
    local docs=articles(18)
    for i=11,18 do docs[i].location="later" end
    c:ingest(docs)
    f:queue(docs[9].id)
    f:pin(docs[10].id,true)
    local calls={}
    local result=sync(c,function(q)
        eq(q.op,"body")
        calls[#calls+1]=q.id
        return listed({item(q.id,{html_content="Text"})})
    end,{phase="files",files=f})
    eq(calls[1],docs[9].id)
    eq(calls[2],docs[10].id)
    eq(result.ready,18)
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
    for _,token in ipairs({"YOUR_READWISE_ACCESS_TOKEN","abc\r\n","",string.rep("a",513)}) do
        assert(not t.prepare({op="list"},token))
    end
    for _,host in ipairs({".example.org","test..example.org","-test.example.org",
        "test-.example.org",string.rep("x",64)..".example.org"}) do
        assert(not t.prepare({op="image",url="https://"..host.."/file"},"test"))
    end
    assert(not t.prepare({op="raw",url="https://cdn.example/"..string.rep("x",16384)},"test"))
    for _,url in ipairs({"https://github.com/other/project","https://github.com.evil.example/path",
        "https://github.com@evil.example/path","http://release-assets.githubusercontent.com/file"}) do
        assert(not t.prepare({op="update",url=url},"secret"))
    end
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

test("throttling during highlight creation, note upload and verification preserves the child ID",function()
    local c=catalog()
    local f=files(c)
    local d=item("throttled-mark",{html_content="Text"})
    c:ingest({d})
    assert(f:save(d))
    c:capture(f:readable(d.id),{{text="Text",pos0="a",drawer="lighten",note="Local note"}})
    local child={id="child",category="highlight",parent_id=d.id,content="Text",notes=""}
    local posts,patches,reads=0,0,0
    local function api(q)
        if q.op=="highlight" then
            posts=posts+1
            if posts==1 then return {code=429} end
            return {code=201,data={id=child.id}}
        end
        eq(q.id,child.id)
        if q.op=="get" then
            reads=reads+1
            if reads==3 then return {code=429} end
            return listed({child})
        end
        eq(q.op,"patch")
        patches=patches+1
        if patches==1 then return {code=429} end
        child.notes=q.body.notes
        return {code=200}
    end
    local options={phase="changes",export=true}
    for _,state in ipairs({"queued","note","note"}) do
        assert(sync(c,api,options).error)
        local mark=c:entries(d.id,1,1)[1]
        eq(mark.status,state)
        if state=="note" then eq(mark.external_id,child.id) end
    end
    eq(sync(c,api,options).sent,1)
    eq(child.notes,"Local note")
    eq(posts,2)
    eq(patches,2)
    eq(c:status().pending,0)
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

test("a throttled read waits for Reader and retries the same page only once",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/retry.db")
    local now,waits=1000,{}
    local function run(q,wait)
        eq(q.cursor,"same")
        waits[#waits+1]=wait
        now=now+wait
        if #waits==2 then return listed({item("ok")}) end
        return {code=429,retry=10}
    end
    local request=require("kowise/runner").new(c,run,function()return now end)
    eq(request({op="list",cursor="same"}).data.results[1].id,"ok")
    eq(c:state("read_times")[2],1010)
    eq(request({op="list",cursor="same"}).code,429)
    eq(table.concat(waits,","),"0,10,0,10")
    eq(c:state("cooldown"),1030)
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
    for _,mode in ipairs({"existing","missing","different","same","changed"}) do
        local c=catalog()
        local f=files(c)
        local d=item("mark-"..mode,{html_content="Exact passage"})
        c:ingest({d})
        assert(f:save(d))
        local mark={text="Exact passage",note="Local note",drawer="lighten",pos0="x",pos1="y"}
        c:capture(f:readable(d.id),{mark},0.1)
        local note,patches="",0
        local r=sync(c,function(q)
            if q.op=="highlight" then return {code=mode=="existing" and 200 or 201,data={id="created"}} end
            if q.op=="patch" then
                patches=patches+1
                note=q.body.notes
                return {code=200}
            end
            local row={id="created",parent_id=d.id,category="highlight",notes=note}
            if mode=="same" or mode=="changed" and patches==0 then
                row.content=mark.text
            elseif mode=="different" or mode=="changed" then
                row.content="Different"
            end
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

test("pending pages and a single sync reach every enabled change and highlight",function()
    local c=catalog()
    local f=files(c)
    local d=item("bookmarks",{html_content="test"})
    c:ingest({d})
    assert(f:save(d))
    for i=1,11 do
        local id=tostring(i)
        c:ingest({item(id)})
        c:edit(id,"location","archive")
    end
    local marks={}
    for i=1,6 do
        marks[i]={text="Point "..i,drawer="lighten",pos0=tostring(i)}
    end
    c:capture(f:readable(d.id),marks,0.2)
    c.config:set("sync","local_changes",false)
    eq(c:status().pending,0)
    c.config:set("sync","local_changes",true)
    eq(c:status().pending,17)
    local edits,highlights,passages={},{},{}
    local total=0
    -- Page three contains the final edit and the first four highlights.
    for page=1,4 do
        local rows,current,pages=c:reviewPage(page,5)
        eq(current,page)
        eq(pages,4)
        eq(#rows,page==4 and 2 or 5)
        for _,op in ipairs(rows) do
            total=total+1
            if op.field then
                assert(not edits[op.id])
                edits[op.id]=true
            else
                eq(op.parent,d.id)
                assert(not highlights[op.key])
                highlights[op.key]=true
                passages[op.passage]=true
            end
        end
    end
    eq(total,17)
    for i=1,11 do assert(edits[tostring(i)]) end
    for _,mark in ipairs(marks) do assert(passages[mark.text]) end
    local server={}
    local r=sync(c,function(q)
        if q.op=="highlight" then
            local id="mark-"..q.body.content
            server[id]={id=id,category="highlight",parent_id=d.id,content=q.body.content,notes=""}
            return {code=201,data={id=id}}
        end
        if q.op=="patch" then
            server[q.id]=item(q.id,q.body)
            return {code=200}
        end
        eq(q.op,"get")
        return listed({server[q.id] or item(q.id)})
    end,{phase="changes",send=true,export=true})
    eq(r.sent,17)
    eq(c:status().pending,0)
    for i=1,11 do eq(server[tostring(i)].location,"archive") end
    for _,mark in ipairs(marks) do eq(server["mark-"..mark.text].parent_id,d.id) end
    c:close()
end)

test("Seen sync sends booleans and verifies Reader timestamps without changing progress",function()
    local json=require("dkjson")
    local opened="2026-03-01T04:30:01Z"
    for _,mode in ipairs({"seen","unseen","missing"}) do
        local seen=mode~="unseen"
        local c=catalog()
        local stamp=seen and opened or json.null
        local server=item("story",{location="feed",first_opened_at=stamp,last_opened_at=stamp,reading_progress=0.6})
        c:ingest({server})
        eq(c:detail(server.id).seen,seen)
        assert(c:edit(server.id,"seen",not seen))
        eq(c:detail(server.id).seen,not seen)
        eq(#c:pendingDocuments(false,true),0)
        local calls={}
        local result=sync(c,function(q)
            calls[#calls+1]=q.op
            if mode=="missing" then return listed({item(server.id)}) end
            if q.op=="get" then return listed({server}) end
            eq(q.op,"patch")
            eq(q.id,server.id)
            eq(helpers.transport.prepare(q,"dummy").body,'{"seen":'..tostring(not seen)..'}')
            server.first_opened_at=seen and json.null or opened
            server.last_opened_at=server.first_opened_at
            return {code=200}
        end,{phase="changes",send=true})
        if mode=="missing" then
            eq(table.concat(calls,","),"get")
            eq(result.sent,0)
            eq(c:status().review,1)
            eq(c:undo(),false)
        else
            eq(table.concat(calls,","),"get,patch,get")
            eq(result.sent,1)
            eq(c:status().edits,0)
            eq(c:detail(server.id).remote.seen,not seen)
            eq(c:detail(server.id).fraction,0.6)
        end
        c:close()
    end
end)
