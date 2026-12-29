local root = assert(os.getenv("KOREADER_ROOT"), "Set KOREADER_ROOT to the unzipped koreader/ directory")
package.path = "./kowise.koplugin/?.lua;"..root.."/common/?.lua;"..root.."/?.lua;"..package.path
-- Use the host build of the same RapidJSON module bundled on Kindle.
local app=os.getenv("KOREADER_APP") or "./.preview/KOReader.app"
package.cpath=package.cpath..";"..app.."/Contents/koreader/common/?.so;/Applications/KOReader.app/Contents/koreader/common/?.so"
local ffi = require("ffi")
-- Run the shipping KOReader binding against the desktop's native SQLite.
ffi.cdef[[
void free(void*);
int mkstemps(char *, int);
ssize_t write(int, const void *, size_t);
int close(int);
]]
package.loaded["ffi/posix_h"] = true
ffi.loadlib = function(lib) return ffi.load(lib) end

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
    local h=assert(io.open(q.path,"wb"))
    body=body or samplePDF()
    assert(h:write(body))
    assert(h:close())
    return {code=200,bytes=#body}
end
local display=dofile("tests/display.lua")
local function widget(c,f,host)
    local h=host or {}
    h.hasToken=h.hasToken or function()return false end
    h.confirm=h.confirm or function(_,_,cb)cb()end
    h.notice=h.notice or function(self,msg)self.last=msg end
    local w=require("kowise/browser"):new{catalog=c,files=f,host=h}
    display.paint(w)
    return w
end
local function machine(c)
    local h=dofile("kowise.koplugin/main.lua"):new{catalog=c,files=files(c),
        ui={menu={registerToMainMenu=function()end}}}
    function h:notice(s)self.last=s end
    function h:confirm(_,fn)fn()end
    function h:token()return "test-token" end
    h.browser=widget(c,h.files,h)
    return h
end


-- A fresh fake KOReader profile, with no network or device dependencies.
local actions,fm={},{}
package.loaded.dispatcher={registerAction=function(_,key,op)actions[key]=op end}
package.loaded.datastorage={getFullDataDir=profileDir}
package.loaded["libs/libkoreader-lfs"]={attributes=function()return "directory" end}
package.loaded["ffi/util"]={df=function()return 1000000000,900000000 end,realpath=function(p)return p end,
    fsyncOpenedFile=function()return true end,fsyncDirectory=function()return true end}
package.loaded.util={makePath=function(p)
    assert(p:match("^[%w%./_%-]+$"))
    return os.execute("mkdir -p "..p)==0
end}
package.loaded["document/documentregistry"]={hasProvider=function()return true end}
package.loaded["apps/filemanager/filemanagerutil"]={openFile=function(ui,file,callback)
    callback()
    ui.file=file
end}
package.loaded["apps/filemanager/filemanager"]=fm
package.loaded["ui/network/manager"]={runWhenConnected=function(_,fn)fn()end}
package.loaded["ui/trapper"]={
    wrap=function(_,fn)fn()end,
    dismissableRunInSubprocess=function(_,fn)return true,fn()end,
}
package.loaded.mime={b64=function()return "ZHVtbXk=" end}

local helpers={
    transport=transport,
    firstChange=function(c)return c.db:one("SELECT * FROM changes ORDER BY at,id,field LIMIT 1")end,
    test=test,eq=eq,item=item,catalog=catalog,files=files,
    sync=sync,listed=listed,widget=widget,display=display,pdfResponse=pdfResponse,
    machine=machine,actions=actions,fm=fm,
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
