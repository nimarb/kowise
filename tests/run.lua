package.path="./kowise.koplugin/?.lua;"..package.path
local host=dofile("tests/host.lua")
local transport=require("kowise/transport")
local function unexpectedRequest(q)error("Unexpected request "..q.op)end
local n = 0
local tmp=assert(os.getenv("KOWISE_TMPDIR"))
local profile
local function profileDir()
    if not profile then
        profile=tmp.."/profile-"..n
        assert(require("util").makePath(profile.."/settings"))
    end
    return profile
end
package.loaded.datastorage.getFullDataDir=profileDir
local function test(name, fn)
    io.write(name, " ... ")
    profile=nil
    transport.fetch=unexpectedRequest
    fn()
    n = n + 1
    print("ok")
end

local function eq(got, expected)
    assert(got == expected, "expected "..tostring(expected)..", got "..tostring(got))
end

local function catalog(path)
    local config=require("kowise/settings").open(path and path..".json")
    return require("kowise/catalog").open(path or ":memory:",false,config)
end

local function item(id, overrides)
    local d = { id=id, location="new", title="A day "..id, author="Jo", site_name="Times",
        category="article", saved_at="2025-03-01T04:30:01Z", tags={}, notes="", reading_progress=0 }
    for k,v in pairs(overrides or {}) do d[k] = v end
    return d
end

local function sync(c,request,options)
    local engine=require("kowise/sync").new(c,request)
    if options and options.plan then return engine:run(options) end
    -- Standalone calls simulate a fresh task, including the host's checkpoint cleanup.
    local opts={}
    for key,value in pairs(options or {}) do opts[key]=value end
    opts.plan={phase=opts.phase or "preview",scope=opts.scope or "active",ids=opts.ids}
    local result=engine:run(opts)
    c:saveState("paused_job",nil)
    return result
end
local function listed(rows,cursor)
    return {code=200,data={results=rows,nextPageCursor=cursor}}
end
local function files(c)
    local f=require("kowise/files")
    return f.new(c,profileDir(),function() return 9000000000 end,{protected=function()return false end})
end
local function samplePDF()
    local body="%PDF-1.6\n"
    local xref="xref\n0 4\n0000000000 65535 f \n"
    for i,entry in ipairs({
        "/Type /Catalog /Pages 2 0 R",
        "/Type /Pages /Kids [3 0 R] /Count 1",
        "/Type /Page /Parent 2 0 R /MediaBox [0 0 300 500] /Resources << >>",
    }) do
        xref=xref..("%010d 00000 n \n"):format(#body)
        body=body..i.." 0 obj\n<< "..entry.." >>\nendobj\n"
    end
    return body..xref.."trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n"..#body.."\n%%EOF\n"
end
local function pdfResponse(q,body)
    eq(q.op,"raw")
    body=body or samplePDF()
    host.write(q.path,body)
    return {code=200,bytes=#body}
end
local function widget(c,f,host)
    local h=host or {}
    h.hasToken=h.hasToken or function()return false end
    h.confirm=h.confirm or function(_,_,cb)cb()end
    h.notice=h.notice or function(self,msg)self.last=msg end
    return require("kowise/browser"):new{catalog=c,files=f,host=h}
end
local function machine(c)
    local h=dofile("kowise.koplugin/main.lua"):new{catalog=c,files=files(c),ui=host.ui()}
    function h:notice(s)self.last=s end
    function h:confirm(_,fn)fn()end
    function h:token()return "test-token" end
    return h
end

local helpers={
    transport=transport,
    firstChange=function(c)return c.db:one("SELECT * FROM changes ORDER BY at,id,field LIMIT 1")end,
    test=test,eq=eq,item=item,catalog=catalog,files=files,
    sync=sync,listed=listed,widget=widget,display=host.display,pdfResponse=pdfResponse,
    machine=machine,actions=host.actions,fm=host.fm,
    read=host.read,write=host.write,ui=host.ui,withFailedSync=host.withFailedSync,
}
local suites={"settings","catalog","files","sync","library","feed","browser","reader","position","background","operations"}
local selected=os.getenv("KOWISE_SUITE")
for _,name in ipairs(suites) do
    if not selected or name==selected then
        print("Running "..name)
        assert(loadfile("tests/suites/"..name..".lua"))(helpers)
    end
end
assert(n>0,"Unknown test suite")
print(("%d tests passed"):format(n))
