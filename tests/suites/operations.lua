local helpers=...
local test,eq,item,catalog=helpers.test,helpers.eq,helpers.item,helpers.catalog
local sync,listed,machine=helpers.sync,helpers.listed,helpers.machine

test("interrupted batches resume metadata only or discard staged cursors after restart",function()
    for _,mode in ipairs({"before","after","discard"}) do
        local stop=mode=="before" and 1 or 2
        local path=os.getenv("KOWISE_TMPDIR").."/intent"..mode..".db"
        local c=catalog(path)
        c.config:set("library","preview_limit",2)
        c.config:set("library","locations",{"inbox","later"})
        sync(c,function(q)return listed({item(q.location.."1",{location=q.location})},q.location.."2")end)
        c:edit("new1","notes","pending")
        local calls={}
        helpers.transport.fetch=function(q)
            calls[#calls+1]=q.op..":"..tostring(q.cursor)
            if #calls==stop then return {code=0,reason="Paused"} end
            return listed({item(q.location.."2",{location=q.location})},q.location.."3")
        end
        local host=machine(c)
        host:start(nil,"load_next")
        eq(c:state("paused_job").kind,"load_next")
        c:close()
        c=catalog(path)
        if mode=="discard" then
            require("kowise/operations").discard(c)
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
    local ops=require("kowise/operations")
    for option,setting in pairs({send="local_changes",export="local_changes",progress="reading_position"}) do
        for _,before in ipairs({false,true}) do
            c.config:set("sync",setting,before)
            local plan=ops.new(c,"sync")
            for _,after in ipairs({false,true}) do
                c.config:set("sync",setting,after)
                eq(ops.options({catalog=c},plan,true)[option],before and after)
            end
        end
        c.config:set("sync",setting,false)
    end
    c:close()
end)

test("a throttled PATCH resumes after restart and rechecks every field before sending",function()
    local path=os.getenv("KOWISE_TMPDIR").."/throttled-edits.db"
    local c=catalog(path)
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
    local h=machine(c)
    h:start(nil,"sync")
    assert(h.transferResult.resumable)
    eq(c:state("paused_job").phase,"changes")
    eq(c:status().waiting,2)
    eq(c:status().review,0)
    c:close()
    c=catalog(path)
    h=machine(c)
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
    assert(h.transferResult.text:match("1 for review"))
    c:close()
end)

test("tag sync resumes after restart without reloading articles or losing cached names",function()
    local path=os.getenv("KOWISE_TMPDIR").."/tag-sync.db"
    local c=catalog(path)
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
        if pages==1 then return listed({{name="Old"}}) end
        if pages==2 then
            eq(r.url,base)
            return listed({{name="Local"},{key="other-tag",name="Other tag"}},"next/+")
        end
        eq(r.url,base.."?pageCursor=next%2F%2B")
        if pages==3 then return {code=0,reason="Paused"} end
        return listed({{name="Last"}})
    end
    local h=machine(c)
    h:start(nil,"sync")
    eq(#c:tagSuggestions(nil,nil,1,5),2)
    h:start(nil,"refresh")
    eq(c:state("paused_job").phase,"tags")
    eq(#c:tagSuggestions(nil,nil,1,5),3)
    c:close()
    c=catalog(path)
    h=machine(c)
    h:resumeTransfer()
    eq(c:state("paused_job"),nil)
    eq(articles,2)
    eq(pages,4)
    eq(#c:tagSuggestions(nil,nil,1,5),3)
    eq(#c:tagSuggestions(nil,"old",1,5),0)
    eq(c:tagSuggestions(nil,"ther",1,5)[1].name,"Other tag")
    eq(#c:tags({},nil,1,5),1)
    eq(c:page({}).count,1)
    c:close()
end)

test("offline preparation retries and verifies only the selection without uploading",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/prepare.db")
    local h=machine(c)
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
    function h.files:verify(plan,worker,scope)
        return verify(self,plan,function(rows,n)
            checked=rows
            return worker(rows,n)
        end,scope)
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

test("a profile storage budget pauses before overflow and resumes after raising the limit",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/quota.db")
    local h=machine(c)
    c.config:set("downloads","storage_mb",0.1)
    helpers.transport.fetch=function(q)return listed({item(q.id,{html_content=string.rep("x",70000)})}) end
    c:ingest({item("quota1"),item("quota2")})
    h:start(nil,"download",h.files:enqueue({"quota1","quota2"}))
    assert(h.files:readable("quota1"))
    eq(h.files:readable("quota2"),nil)
    assert(h.transferResult.budgetReached and h.transferResult.resumable)
    assert(h.files:usage()<=104858)
    eq(c:state("paused_job").kind,"download")
    c.config:set("downloads","storage_mb",1)
    h:resumeTransfer()
    assert(h.files:readable("quota2"))
    assert(h.files:readable("quota1"))
    eq(c:state("paused_job"),nil)
    c:close()
end)

test("Markdown backup is local, repeatable and contains only document notes and local passages",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/backup.db")
    local h=machine(c)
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
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/diagnostics.db")
    local h=machine(c)
    local d=item("log",{html_content="Text"})
    helpers.transport.fetch=function(q)return listed({d})end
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
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/verify-resume.db")
    local h=machine(c)
    c.config:set("sync","airplane_mode",true)
    for i=1,35 do
        local d=item("copy"..i,{html_content="Ready"})
        c:ingest({d})
        assert(h.files:save(d))
    end
    local plan=require("kowise/operations").new(c,"verify")
    local _,err=h.files:verify(plan,function(rows,n)
        if n>0 then return end
        return {}
    end)
    eq(err,"Paused")
    eq(c:state("paused_job").checked,32)
    c:close()
    local checks=0
    h.files.checks.provider=function()checks=checks+1 return true end
    h:resumeTransfer()
    eq(checks,3)
    assert(h.transferResult.complete)
    eq(c:state("paused_job"),nil)
    c:close()
end)
