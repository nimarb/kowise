local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget=helpers.sync,helpers.listed,helpers.widget

test("a nonmodal worker follows KOReader between hosts, pauses and resumes only missing files",function()
    local trap=require("ui/trapper")
    local wrap,run=trap.wrap,trap.dismissableRunInSubprocess
    local co
    trap.wrap=function(_,fn)
        co=coroutine.create(fn)
        assert(coroutine.resume(co))
    end
    trap.dismissableRunInSubprocess=function(_,fn,signal)
        -- Trapper installs a modal input grab for a string or nil.
        eq(type(signal),"table")
        signal.dismiss_callback=function()assert(coroutine.resume(co,false))end
        if not coroutine.yield() then return false end
        return true,fn()
    end
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/nonmodal.db")
    local f=files(c)
    c:ingest({item("t1"),item("t2")})
    local ids=f:enqueue({"t1","t2"})
    local module=dofile("kowise.koplugin/main.lua")
    function module:token()return "offline-test" end
    local function boot()
        local h=module:new{ui=helpers.ui(),catalog=c,files=f}
        h.browser=widget(c,f,h)
        return h
    end
    local calls={}
    helpers.transport.fetch=function(q)
        calls[#calls+1]=q.id
        return listed({item(q.id,{html_content="Text"})})
    end
    local h=boot()
    h:start(h.browser,"download",ids)
    h.browser:setView({location="later"})
    eq(#calls,0)
    local job=h.transfer
    require("ui/uimanager"):close(h.browser)
    h.ui.tearing_down=true
    h:onCloseWidget()
    local nextHost=boot()
    eq(nextHost.transfer,job)
    assert(coroutine.resume(co,true))
    eq(calls[1],"t1")
    assert(coroutine.resume(co,true)) -- conversion worker
    assert(f:readable("t1"))
    nextHost:pauseTransfer()
    eq(coroutine.status(co),"dead")
    eq(nextHost.transfer,nil)
    eq(nextHost.transferResult.completed,1)
    eq(nextHost.transferResult.total,2)
    assert(not nextHost.transferResult.complete)
    eq(#calls,1)
    assert(nextHost.transferResult.resumable)
    nextHost:resumeTransfer()
    assert(nextHost.transfer)
    assert(coroutine.resume(co,true))
    assert(coroutine.resume(co,true)) -- conversion worker
    eq(coroutine.status(co),"dead")
    eq(calls[2],"t2")
    assert(f:readable("t2"))
    assert(nextHost.transferResult.complete)
    local clearOld=require("ui/uimanager").later
    clearOld()
    eq(nextHost.transferResult,nil)
    c:ingest({item("t3")})
    nextHost:start(nextHost.browser,"download",f:enqueue({"t3"}))
    clearOld()
    assert(nextHost.transfer)
    nextHost:onSuspend()
    eq(coroutine.status(co),"dead")
    eq(#calls,2)
    eq(nextHost.transfer,nil)
    trap.wrap,trap.dismissableRunInSubprocess=wrap,run
    c:close()
end)

test("changing a queued edit while Reader is being checked prevents a stale write",function()
    local c=catalog()
    local d=item("edit-while-syncing")
    c:ingest({d})
    c:edit(d.id,"location","archive")
    c:edit(d.id,"notes","send this")
    local r=sync(c,function(q)
        if q.op=="patch" then
            eq(q.body.location,nil)
            eq(q.body.notes,"send this")
            d.notes=q.body.notes
            return {code=200}
        end
        eq(q.op,"get")
        if d.notes=="" then c:edit(d.id,"location","later") end
        return listed({d})
    end,{phase="changes",send=true})
    eq(r.sent,1)
    eq(c:detail(d.id).location,"later")
    eq(helpers.firstChange(c).state,"queued")
    c:close()
end)

test("progress saved during a pending upload survives verification",function()
    local c=catalog()
    local f=files(c)
    local d=item("turn-during-patch",{html_content="Text"})
    c:ingest({d})
    c.config:set("sync","reading_position",true)
    assert(f:save(d))
    local path=f:readable(d.id)
    c:capture(path,nil,0.4)
    local function api(q)
        if q.op=="get" then return listed({d}) end
        eq(q.op,"patch")
        if d.reading_progress==0 then c:capture(path,nil,0.8) end
        d.reading_progress=q.body.reading_progress
        return {code=200}
    end
    local options={phase="changes",progress=true}
    eq(sync(c,api,options).sent,1)
    eq(d.reading_progress,0.4)
    eq(helpers.firstChange(c).state,"queued")
    eq(sync(c,api,options).sent,1)
    eq(d.reading_progress,0.8)
    eq(c:status().edits,0)
    c:close()
end)

test("editing a highlight note during upload queues the revision on the same child",function()
    local c=catalog()
    local f=files(c)
    local d=item("note-during-patch",{html_content="Text"})
    c:ingest({d})
    assert(f:save(d))
    local path=f:readable(d.id)
    local mark={drawer="lighten",pos0="a",text="Text",note="first"}
    c:capture(path,{mark},0.1)
    local child={id="child",category="highlight",parent_id=d.id,content=mark.text,notes=""}
    local posts=0
    local function api(q)
        if q.op=="highlight" then
            posts=posts+1
            return {code=201,data={id=child.id}}
        end
        eq(q.id,child.id)
        if q.op=="get" then return listed({child}) end
        eq(q.op,"patch")
        if child.notes=="" then
            mark.note="second"
            c:capture(path,{mark},0.1)
        end
        child.notes=q.body.notes
        return {code=200}
    end
    local options={phase="changes",export=true}
    eq(sync(c,api,options).sent,1)
    eq(child.notes,"first")
    eq(c:entries(d.id,1,5)[1].status,"note")
    eq(sync(c,api,options).sent,1)
    eq(child.notes,"second")
    eq(posts,1)
    eq(c:entries(d.id,1,5)[1].status,"sent")
    c:close()
end)

test("starting sync from a book closes the panel and keeps a page turned during sync",function()
    local c=catalog()
    local h=dofile("kowise.koplugin/main.lua"):new{catalog=c,ui={
        menu={registerToMainMenu=function()end},document={file="open.html"},view={footer={percent_finished=0.1}},
    }}
    h.managed={id="open",kind="html"}
    local jumps=0
    function h:resumePosition()jumps=jumps+1 end
    local function run(position)
        h.browser={mode="sync",onCloseWidget=function()h.browser=nil end}
        require("kowise/transfer").run(h,function()
            eq(h.browser,nil)
            h.ui.view.footer.percent_finished=position
            return {message="Done"}
        end,nil,true)
        assert(h.transferResult.complete)
    end
    run(0.3)
    eq(jumps,0)
    run(0.3)
    eq(jumps,1)
    c:close()
end)

test("note and tag editors keep changes received in a background refresh",function()
    local c=catalog()
    local d=item("parallel",{notes="original",tags={"A"}})
    c:ingest({d})
    local w=widget(c,files(c))
    local saveNote
    function w:input(_,_,fn)saveNote=fn end
    local snapshot=c:detail(d.id)
    w:note(snapshot)
    d.notes="phone note"
    d.tags={"A","phone"}
    c:ingest({d})
    saveNote("Kindle note")
    w:toggle(snapshot,"kindle")
    local r=sync(c,function(q)
        if q.op=="get" then return listed({d}) end
        eq(q.body.notes,nil)
        d.tags=q.body.tags
        return {code=200}
    end,{phase="changes",send=true})
    eq(d.notes,"phone note")
    eq(table.concat(d.tags,","),"A,kindle,phone")
    eq(r.sent,1)
    eq(helpers.firstChange(c).state,"review")
    eq(c:detail(d.id).notes,"Kindle note")
    c:close()
end)

test("a local deletion while the highlight is being created suppresses its note",function()
    local c=catalog()
    local f=files(c)
    local d=item("delete-pending",{html_content="Text"})
    c:ingest({d})
    assert(f:save(d))
    local path=f:readable(d.id)
    c:capture(path,{{text="Text",pos0="a",drawer="lighten",note="private"}},0.1)
    sync(c,function(q)
        eq(q.op,"highlight")
        c:capture(path,{},0.1)
        return {code=201,data={id="child"}}
    end,{phase="changes",export=true})
    eq(c:entries(d.id,1,5)[1].status,"local")
    eq(c:entries(d.id,1,5)[1].has_anchor,0)
    eq(#c:pendingMarks(),0)
    c:close()
end)

test("pause before dispatch leaves a throttled highlight eligible and never posts",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/throttled-highlight.db")
    local f=files(c)
    local d=item("highlight-delay",{html_content="text"})
    c:ingest({d})
    assert(f:save(d))
    c:capture(f:readable(d.id),{{text="text",pos0="a",drawer="lighten"}},0.1)
    local times={}
    for i=1,50 do times[i]=100 end
    c:saveState("write_times",times)
    local Runner=require("kowise/runner")
    local trap=require("ui/trapper")
    local old=trap.dismissableRunInSubprocess
    local active,attempts=true,0
    local job={catalog=c,report=function(_,q,delay)eq(delay,61)end}
    local worker=Runner.worker("dummy",function()return active end,job,function()error("must not dispatch")end)
    trap.dismissableRunInSubprocess=function()
        attempts=attempts+1
        active=false
        return true,true
    end
    local r=sync(c,Runner.new(c,worker,function()return 100 end),{phase="changes",export=true})
    trap.dismissableRunInSubprocess=old
    eq(attempts,1)
    eq(r.error,"Paused")
    eq(c:entries(d.id,1,5)[1].status,"queued")
    eq(#c:pendingMarks(),1)
    c:close()
end)

test("offscreen body progress dirties only the transfer bar",function()
    local h={browser={mode="library",model={rows={{id="visible"}}}}}
    local refreshes={}
    function h:updateTransfer(layout)refreshes[#refreshes+1]=not not layout end
    local job=setmetatable({host=h},require("kowise/transfer"))
    for i,id in ipairs({"outside","other","visible","outside"}) do
        job:report({op="body",id=id,completed=i-1,total=4})
    end
    eq(#refreshes,4)
    eq(refreshes[1],false)
    eq(refreshes[2],false)
    eq(refreshes[3],true)
    eq(refreshes[4],true)
end)
