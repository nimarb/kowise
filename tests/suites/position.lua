local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed=helpers.sync,helpers.listed

test("optional progress export advances only managed non-PDFs and will never rewind Reader",function()
    local c=catalog()
    local f=files(c)
    local d=item("chapter",{html_content="Text",reading_progress=0.1})
    c:ingest({d})
    assert(f:save(d))
    c:capture(f:readable(d.id),nil,0.2)
    eq(c:status().edits,0)
    c.config:set("sync","reading_position",true)
    c:capture(f:readable(d.id),nil,0.3)
    c:capture(f:readable(d.id),nil,0.34)
    eq(c:status().edits,1)
    local writes=0
    local function api(q)
        if q.op=="patch" then
            writes=writes+1
            eq(q.body.reading_progress,0.34)
            d.reading_progress=q.body.reading_progress
            return {code=200}
        end
        eq(q.op,"get")
        return listed({d})
    end
    sync(c,api,{phase="changes",send=true})
    eq(writes,0)
    sync(c,api,{phase="changes",progress=true})
    eq(writes,1)
    eq(c:status().edits,0)
    local pdf=item("pages",{category="pdf",raw_source_url="https://invalid.test/pdf"})
    c:ingest({pdf})
    assert(f:save(pdf,helpers.pdfResponse))
    c:capture(f:readable(pdf.id),nil,0.82)
    eq(c:status().edits,0)
    c:close()
end)

test("a cached Reader position resumes once, native rounding never echoes, a page turn uploads",function()
    local module=dofile("kowise.koplugin/main.lua")
    local dir=os.getenv("KOWISE_TMPDIR").."/positions/kowise-library"
    assert(require("util").makePath(dir))
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/positions.db")
    local f=require("kowise/files").new(c,dir,function()return 1000000000 end)
    local d=item("restore",{html_content="Test",reading_progress=0.416})
    c:ingest({d})
    assert(f:save(d))
    local path=f:readable(d.id)
    c.config:set("sync","airplane_mode",true)
    local current=1
    local saved={}
    local jumps=0
    local function boot()
        local ui={menu={registerToMainMenu=function()end},view={view_mode="page"},
            document={file=path,getPageCount=function()return 21 end},
            rolling={getLastPercent=function()return current/21 end},
            doc_settings={readSetting=function(_,k)return saved[k] end,
                saveSetting=function(_,k,v)saved[k]=v end},
            handleEvent=function(_,event)
                eq(event.handler,"onGotoPage")
                current=event.args[1]
                jumps=jumps+1
                return true
            end}
        local h=module:new{ui=ui,catalog=c,files=f}
        h:onReaderReady()
        return h
    end
    local h=boot()
    eq(current,1)
    h:onCloseDocument()
    c.config:set("sync","reading_position",true)
    h=boot()
    eq(current,9)
    eq(jumps,1)
    h:onSaveSettings()
    eq(c:status().edits,0)
    current=10
    h:onCloseDocument()
    local op=assert(helpers.firstChange(c))
    eq(op.field,"reading_progress")
    assert(math.abs(tonumber(op.wanted)-10/21)<1e-8)
    current=2 -- an intentional reread should keep its native location
    h=boot()
    eq(jumps,1)
    eq(current,2)
    d.reading_progress=0.6
    c:ingest({d})
    h:resumePosition()
    eq(current,13)
    eq(jumps,2)
    eq(helpers.firstChange(c).wanted,op.wanted)
    d.reading_progress=0.15
    c:ingest({d})
    h:resumePosition()
    eq(current,13)
    eq(jumps,2)
    h:onCloseDocument()
end)

test("scroll mode converts fractions to percent and ignores invalid or unsupported positions",function()
    local p=require("kowise/position")
    local calls=0
    local ui={view={view_mode="scroll"},rolling={getLastPercent=function()return 0.21 end},
        handleEvent=function(_,e)
            eq(e.handler,"onGotoPercent")
            eq(e.args[1],62.5)
            calls=calls+1
            return true
        end}
    for _,value in ipairs({-1,2,0/0,0.1,0,"0.4",false}) do assert(not p.restore(ui,value)) end
    assert(p.restore(ui,0.625))
    eq(calls,1)
    assert(p.supported({kind="epub"}))
    assert(not p.supported({kind="pdf"}))
end)

test("concurrent reading keeps the furthest position and holds an apparent Reader reset for review",function()
    local c=catalog()
    local f=files(c)
    local d=item("race",{html_content="Test",reading_progress=0.1})
    c.config:set("sync","reading_position",true)
    c:ingest({d})
    assert(f:save(d))
    local path=f:readable(d.id)
    local patches=0
    local function api(q)
        if q.op=="patch" then
            assert(q.body.reading_progress>d.reading_progress)
            patches=patches+1
            d.reading_progress=q.body.reading_progress
            return {code=200}
        end
        eq(q.op,"get")
        return listed({d})
    end
    local options={phase="changes",progress=true}
    c:capture(path,nil,0.405)
    d.reading_progress=0.32
    eq(sync(c,api,options).sent,1)
    eq(d.reading_progress,0.405)
    c:capture(path,nil,0.409)
    d.reading_progress=0.71
    eq(sync(c,api,options).sent,1)
    eq(patches,1)
    eq(c:status().edits,0)
    eq(c:resume().fraction,0.71)
    eq(c:page({preset="continue"}).rows[1].fraction,0.71)
    c:capture(path,nil,0.82)
    d.reading_progress=0
    sync(c,api,options)
    eq(helpers.firstChange(c).state,"review")
    eq(patches,1)
    eq(helpers.firstChange(c).reason,"Reader moved back")
    c:close()
end)

test("limited sync refreshes only one recently read copy beyond the preview window",function()
    local c=catalog()
    c.config:set("library","locations",{"inbox"})
    local f=files(c)
    c.config:set("library","preview_limit",1)
    c.config:set("sync","reading_position",true)
    local d=item("older",{html_content="Test",reading_progress=0.32})
    c:ingest({d})
    assert(f:save(d))
    c:capture(f:readable(d.id),nil,0.32)
    d.reading_progress=0.57
    local gets=0
    local function api(q)
        if q.op=="list" then
            eq(q.page_size,1)
            return listed({item("different")},"next")
        end
        eq(q.op,"get")
        eq(q.id,"older")
        gets=gets+1
        return listed({d})
    end
    eq(sync(c,api,{progress=false}).error,nil)
    eq(gets,0)
    eq(sync(c,api,{progress=true}).error,nil)
    eq(gets,1)
    eq(c:detail("older").fraction,0.57)
    eq(c:page({}).count,1)
    eq(c:page({}).rows[1].id,"different")
    eq(sync(c,api,{progress=true,metadata_only=true}).error,nil)
    eq(gets,1)
    c:close()
end)
