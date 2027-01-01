local helpers=...
local test,eq,item,catalog=helpers.test,helpers.eq,helpers.item,helpers.catalog
local sync,listed,machine=helpers.sync,helpers.listed,helpers.machine

local function openProfile()
    local c=helpers.disk()
    return c,machine(c)
end

test("an explicit download survives low space and is counted once after a crash at publication",function()
    local c,h=openProfile()
    local d=item("saved",{html_content="Text"})
    c:ingest({d})
    helpers.transport.fetch=function(q)
        eq(q.id,d.id)
        return listed({d})
    end
    h.files.free=function()return 200*1024*1024 end
    h:start(nil,"download",h.files:queue(d.id))
    assert(h.transferResult.resumable)
    eq(h.transferResult.status,"storage")
    eq(h.files:readable(d.id),nil)
    c:close()

    c,h=openProfile()
    local publish=h.files.publish
    function h.files:publish(...)
        assert(publish(self,...))
        error("power loss")
    end
    h:resumeTransfer()
    assert(h.files:readable(d.id))
    c:close()

    c,h=openProfile()
    helpers.transport.fetch=function()error("already downloaded")end
    h:resumeTransfer()
    assert(h.transferResult.complete and h.files:readable(d.id))
    eq(h.transferResult.ready,1)
    assert(h.transferResult.text:match("1 saved, 0 failed"))
    c:close()
end)

test("a resumed sync reports all confirmations and failures, including before a tag outage",function()
    local c,h=openProfile()
    c.config:set("downloads","selection","manual")
    local a,b=item("a"),item("b",{html_content="Body"})
    c:ingest({a,b})
    c:editMany({"a","b"},"location","archive")
    h.files:enqueue({"a","b"})
    local stage=1
    helpers.transport.fetch=function(q)
        if q.op=="list" then return listed({a,b}) end
        local d=q.id=="a" and a or b
        if q.op=="get" then return listed({d}) end
        if q.op=="patch" then
            if d==b and stage==1 then return {code=429,retry=150} end
            d.location=q.body.location
            return {code=200}
        end
        if q.op=="body" then return listed(d==a and {} or {b}) end
        eq(q.op,"tags")
        if stage==2 then return {code=503,reason="HTTP 503"} end
        return listed({})
    end
    h:start(nil,"sync")
    for i=2,3 do
        assert(h.transferResult.resumable,h.transferResult.text)
        eq(h.transferResult.status,i==2 and "rate_limited" or "interrupted")
        eq(c:state("last_success"),nil)
        c:close()
        stage=i
        c,h=openProfile()
        c:saveState("cooldown",0)
        h:resumeTransfer()
    end
    eq(h.transferResult.status,"incomplete")
    assert(h.transferResult.text:match("1 saved, 1 failed, 2 confirmed"),h.transferResult.text)
    eq(c:state("last_success"),nil)
    eq(c:state("paused_job"),nil)
    c:close()
end)

test("interrupted batches resume metadata only or discard staged cursors after restart",function()
    for _,mode in ipairs({"before","after","disconnect","discard"}) do
        local stop=mode=="before" and 1 or 2
        local c=helpers.disk(mode)
        c.config:set("library","preview_limit",2)
        c.config:set("library","locations",{"inbox","later"})
        sync(c,function(q)return listed({item(q.location.."1",{location=q.location})},q.location.."2")end)
        c:edit("new1","notes","pending")
        local calls={}
        helpers.transport.fetch=function(q)
            calls[#calls+1]=q.op..":"..tostring(q.cursor)
            if #calls==stop then return {code=0,reason=mode=="disconnect" and "Connection lost" or "Paused"} end
            return listed({item(q.location.."2",{location=q.location})},q.location.."3")
        end
        local host=machine(c)
        host:start(nil,"load_next")
        eq(c:state("paused_job").kind,"load_next")
        c:close()
        c=helpers.disk(mode)
        if mode=="discard" then
            require("kowise/sync").discard(c)
            assert(not c:state("scan"))
            eq(c:batchState().number,1)
            assert(c:batchState().more)
            sync(c,function(q)
                eq(q.cursor,nil)
                return listed({item("fresh"..q.location,{location=q.location})})
            end)
            eq(c:batchState().number,1)
        else
            machine(c):resumeTransfer()
            eq(c:batchState().number,2)
            eq(table.concat(calls,","),stop==1 and "list:new2,list:new2,list:later2" or "list:new2,list:later2,list:later2")
        end
        eq(c:state("paused_job"),nil)
        eq(c:status().edits,1)
        c:close()
    end
end)

test("resume only allows uploads enabled both at start and at resume",function()
    local c=catalog()
    local Sync=require("kowise/sync")
    for option,setting in pairs({send="local_changes",progress="reading_position"}) do
        for _,before in ipairs({false,true}) do
            c.config:set("sync",setting,before)
            local plan=Sync.plan({catalog=c},"sync")
            for _,after in ipairs({false,true}) do
                c.config:set("sync",setting,after)
                eq(Sync.new({catalog=c},plan)[option],before and after)
            end
        end
        c.config:set("sync",setting,false)
    end
    c:close()
end)

test("a throttled PATCH resumes after restart and rechecks every field before sending",function()
    local c,h=openProfile()
    c.config:set("downloads","selection","manual")
    local d=item("throttled")
    c:ingest({d})
    c:edit(d.id,"location","archive")
    c:edit(d.id,"notes","Kindle")
    local patches,gets=0,0
    helpers.transport.fetch=function(q)
        if q.op=="list" then return listed({}) end
        if q.op=="tags" then return listed({}) end
        if q.op=="get" then
            gets=gets+1
            return listed({d})
        end
        eq(q.op,"patch")
        patches=patches+1
        eq(q.body.location,"archive")
        if patches==1 then
            eq(q.body.notes,"Kindle")
            return {code=429,retry=91}
        end
        eq(q.body.notes,nil)
        d.location=q.body.location
        return {code=200}
    end
    h:start(nil,"sync")
    assert(h.transferResult.resumable)
    eq(c:state("paused_job").phase,"changes")
    eq(c:status().waiting,2)
    eq(c:status().review,0)
    c:close()
    c,h=openProfile()
    h:resumeTransfer()
    assert(h.transferResult.resumable)
    eq(gets,1)
    eq(patches,1)
    c:saveState("cooldown",os.time()-1)
    d.notes="edited during cooldown"
    h:resumeTransfer()
    eq(gets,3)
    eq(patches,2)
    eq(c:status().waiting,0)
    eq(c:status().review,1)
    eq(c:state("paused_job"),nil)
    eq(c:state("last_success"),nil)
    eq(h.transferResult.status,"needs_review")
    assert(h.transferResult.text:match("1 for review"))
    c:close()
end)

test("tag sync resumes after restart without reloading articles or losing cached names",function()
    local c,h=openProfile()
    c.config:set("downloads","selection","manual")
    c.config:set("library","preview_limit",1)
    c.config:set("library","locations",{"inbox"})
    local pages,articles=0,0
    helpers.transport.fetch=function(q,token)
        if q.op=="list" then
            articles=articles+1
            return listed({item("one",{tags={"Local"}})})
        end
        eq(q.op,"tags")
        pages=pages+1
        local r=helpers.transport.prepare(q,token)
        eq(r.method,"GET")
        local base="https://readwise.io/api/v3/tags/"
        if pages==1 then return {code=503,reason="HTTP 503"} end
        if pages==2 then return listed({{name="Old"}}) end
        if pages==3 then
            eq(r.url,base)
            return listed({{name="Local"},{key="other-tag",name="Other tag"}},"next/+")
        end
        eq(r.url,base.."?pageCursor=next%2F%2B")
        if pages==4 then return {code=0,reason="Paused"} end
        return listed({{name="Last"}})
    end
    h:start(nil,"sync")
    eq(h.transferResult.status,"interrupted")
    assert(h.transferResult.resumable)
    eq(c:state("last_success"),nil)
    h:resumeTransfer()
    assert(c:state("last_success"))
    eq(#c:tagSuggestions(nil,nil,1,5),2)
    h:start(nil,"refresh")
    eq(c:state("paused_job").phase,"tags")
    eq(#c:tagSuggestions(nil,nil,1,5),3)
    c:close()
    c,h=openProfile()
    h:resumeTransfer()
    eq(c:state("paused_job"),nil)
    eq(articles,2)
    eq(pages,5)
    eq(#c:tagSuggestions(nil,nil,1,5),3)
    eq(#c:tagSuggestions(nil,"old",1,5),0)
    eq(c:tagSuggestions(nil,"ther",1,5)[1].name,"Other tag")
    eq(#c:tags({},nil,1,5),1)
    eq(c:page({}).count,1)
    c:close()
end)

test("offline preparation retries and verifies only the selection without uploading",function()
    local c,h=openProfile()
    c:ingest({item("active"),item("archived",{location="archive"})})
    h.files:fail("active","network")
    h.files:fail("archived","network")
    c:edit("active","notes","pending")
    local calls=0
    helpers.transport.fetch=function(q)
        calls=calls+1
        eq(q.op,"body")
        eq(q.id,"active")
        return listed({item(q.id,{html_content="Text"})})
    end
    local checked
    local verify=h.files.verify
    function h.files:verify(plan,worker,scope,checkpoint)
        return verify(self,plan,function(rows,n)
            checked=rows
            return worker(rows,n)
        end,scope,checkpoint)
    end
    h:start(nil,"prepare")
    eq(calls,1)
    eq(#checked,1)
    eq(checked[1].id,"active")
    eq(c:state("last_transfer").kind,"prepare")
    assert(h.transferResult.complete)
    eq(c:state("last_success"),nil)
    eq(c:status().edits,1)
    assert(h.files:readable("active"))
    eq(c:detail("archived").state,"failed")
    c.config:set("sync","airplane_mode",true)
    h:start(nil,"prepare")
    eq(calls,1)
    eq(c:state("paused_job"),nil)
    c:close()
end)

test("a full budget keeps the last copy until its replacement is saved",function()
    local c,h=openProfile()
    c.config:set("downloads","recent_count",1)
    c.config:set("downloads","storage_mb",0.1)
    local old=helpers.saved(c,item("old",{html_content=string.rep("x",70000)}))
    local new=item("new",{saved_at="2025-03-02T00:00:00Z",html_content=string.rep("x",120000)})
    helpers.transport.fetch=function()return listed({new})end
    c:ingest({new})
    h:start(nil,"download",h.files:queue(new.id))
    eq(h.files:readable("old"),old)
    eq(h.files:readable("new"),nil)
    assert(h.transferResult.budgetReached and h.transferResult.resumable)
    assert(h.files:usage()<=104858)
    eq(c:state("paused_job").kind,"download")
    c.config:set("downloads","storage_mb",1)
    h:resumeTransfer()
    assert(h.files:readable("new"))
    eq(io.open(old),nil)
    eq(c:state("paused_job"),nil)
    c:close()
end)

test("Markdown backup is local, repeatable and contains only document notes and local passages",function()
    local c,h=openProfile()
    c.config:set("sync","airplane_mode",true)
    local d=item("backup",{html_content="Text",title="Title of book ![cover](https://img.invalid/cover)"})
    c:ingest({d,{id="remote-only",category="highlight",parent_id=d.id,content="Another person's passage"}})
    c:edit(d.id,"notes","local draft\r<img src='https://img.invalid/n'>\r# heading\r\n![[embed]]")
    assert(h.files:save(d))
    c:capture(h.files:readable(d.id),{{text="My quote",note="first\nsecond",pos0="a",drawer="lighten"}},0.1)
    h:start(nil,"export")
    local path=c:state("last_export")
    assert(path:match("%.md$"))
    local body=helpers.read(path)
    for _,text in ipairs({"Title of book","local draft","My quote","first\n> second"}) do assert(body:find(text,1,true)) end
    for _,text in ipairs({"Another person's passage","test-token",h.files.root,"![","<img"}) do
        assert(not body:find(text,1,true))
    end
    assert(body:find("\n> \\# heading\n> \\!",1,true))
    h:start(nil,"export")
    assert(path~=c:state("last_export"))
    eq(c:status().waiting,2)
    eq(c:status().pending,2)
    eq(c:status().edits,1)
    c:close()
end)

test("diagnostics distinguish local, enabled, and conflicted edits and persist successful sync",function()
    local c,h=openProfile()
    local d=item("log",{html_content="Text"})
    helpers.transport.fetch=function(q)return listed(q.op=="tags" and {} or {d})end
    c.config:set("downloads","selection","manual")
    h:start(nil,"sync")
    local record=c:state("last_success")
    assert(record and record.time)
    -- Distinguish the saved success from a second sync in the same second.
    record.time=record.time-60
    c:saveState("last_success",record)
    c.config:set("sync","local_changes",false)
    c:edit(d.id,"notes","offline changes")
    eq(c:status().localOnly,1)
    eq(c:status().pending,0)
    c.config:set("sync","local_changes",true)
    eq(c:status().waiting,1)
    c:setChange(helpers.firstChange(c),"review","Changed remotely")
    c.config:set("sync","local_changes",false)
    eq(c:status().review,1)
    eq(c:status().pending,1)
    c:saveState("cooldown",os.time()+20)
    local calls=0
    helpers.transport.fetch=function()calls=calls+1 end
    h:start(nil,"sync")
    eq(c:state("last_success").time,record.time)
    eq(calls,0)
    assert(not h.transferResult.complete)
    c:close()
end)

test("verification resumes after the last complete batch without needing a network",function()
    local c,h=openProfile()
    c.config:set("sync","airplane_mode",true)
    for i=1,35 do
        local d=item("copy"..i,{html_content="Ready"})
        c:ingest({d})
        assert(h.files:save(d))
    end
    local Sync=require("kowise/sync")
    local plan=Sync.plan(h,"verify")
    local engine=Sync.new(h,plan)
    local _,err=h.files:verify(plan,function(rows,n)
        if n>0 then return end
        return {}
    end,nil,function()engine:checkpoint()end)
    eq(err.status,"paused")
    eq(c:state("paused_job").checked,32)
    c:close()
    c,h=openProfile()
    local checks=0
    h.files.checks.provider=function()checks=checks+1 return true end
    h:resumeTransfer()
    eq(checks,3)
    assert(h.transferResult.complete)
    eq(c:state("paused_job"),nil)
    c:close()
end)
