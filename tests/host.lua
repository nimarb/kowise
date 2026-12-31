local root = assert(os.getenv("KOREADER_ROOT"), "Set KOREADER_ROOT to the unzipped koreader/ directory")
package.path = root.."/common/?.lua;"..root.."/?.lua;"..package.path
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
int fsync(int);
]]
package.loaded["ffi/posix_h"] = true
function ffi.loadlib(lib,version)
    if lib~="crypto" then return ffi.load(lib) end
    -- Verify signatures with KOReader's bundled LibreSSL.
    if ffi.os=="OSX" then return ffi.load(app.."/Contents/koreader/libs/libcrypto."..version..".dylib") end
    return ffi.load("libcrypto.so."..version)
end

local display=dofile("tests/display.lua")
-- A fresh fake KOReader profile, with no network or device dependencies.
local actions,fm={},{}
package.loaded.dispatcher={registerAction=function(_,key,op)actions[key]=op end}
package.loaded.datastorage={}
package.loaded["libs/libkoreader-lfs"]={attributes=function()return "directory" end}
package.loaded["ffi/util"]={df=function()return 1000000000,900000000 end,realpath=function(p)return p end,
    fsyncOpenedFile=function(fd)return ffi.C.fsync(fd)==0 end,fsyncDirectory=function()return true end}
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

local host={display=display,actions=actions,fm=fm}
function host.ui()
    return {menu={registerToMainMenu=function()end}}
end

function host.read(path)
    local file=assert(io.open(path,"rb"))
    local body=assert(file:read("*a"))
    assert(file:close())
    return body
end

function host.write(path,body)
    local file=assert(io.open(path,"wb"))
    assert(file:write(body))
    assert(file:close())
end

function host.withFailedSync(run)
    local util=require("ffi/util")
    local sync=util.fsyncOpenedFile
    util.fsyncOpenedFile=function()return false end
    local ok,err=pcall(run)
    util.fsyncOpenedFile=sync
    assert(ok,err)
end

return host
