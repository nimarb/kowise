-- Installed with the ZIP. Only the confirmed release can try a pending update.
local Boot={limit=1024*1024}

local function read(path,limit)
    local f=assert(io.open(path,"rb"))
    local body=f:read(limit+1)
    f:close()
    assert(body and #body<=limit)
    return body
end

local function verifier(root)
    local hex=read(root.."/update.pub",65)
    assert(#hex==65 and hex:match("^[0-9a-f]+\n$"))
    local key=hex:sub(1,64):gsub("..",function(s)return string.char(tonumber(s,16))end)
    local ffi=require("ffi")
    ffi.cdef[[
        int ED25519_verify(const uint8_t *, size_t, const uint8_t *, const uint8_t *);
    ]]
    local crypto=ffi.loadlib("crypto","57")
    assert(crypto.ED25519_verify)
    return function(message,signature)
        return #signature==64 and crypto.ED25519_verify(message,#message,signature,key)==1
    end
end

-- Always authenticate the complete release before compiling any of its Lua.
local function unpackRelease(self,raw)
    if type(raw)~="string" or #raw>self.limit or #raw<=64 then return end
    local message=raw:sub(65)
    if not self.verify(message,raw:sub(1,64)) then return end
    local schema,minimum,version,pos=message:match("^KOWISE stable 1 (%d+) (%d+) v([%d.]+)\n()")
    if not pos or #minimum~=12 or tonumber(minimum)>self.reader then
        return nil,"Incompatible update. Check KOReader and the manual KOWise release."
    end
    local bundle=load(message:sub(pos),"@kowise-"..version,"t")
    if bundle then return {bundle=bundle,version=version,schema=schema} end
end

function Boot.open(root,base)
    local self={root=root,version=base,limit=Boot.limit,read=read,unpackRelease=unpackRelease}
    local verified,verify=pcall(verifier,root)
    local supported,reader=pcall(function()return require("version"):getNormalizedCurrentVersion()end)
    if not verified then
        self.error="Updates unavailable. Install an official KOWise ZIP and a supported KOReader build."
    elseif not supported or not reader or reader<202607010000 then
        self.error="Updates require KOReader 2026.07.1 or later."
    else
        self.verify,self.reader=verify,reader
    end
    local raw=read(root.."/update.current",self.limit)
    if raw=="base\n" then
        local installer=dofile(root.."/updater.lua")
        return setmetatable(self,installer),assert(loadfile(root.."/app.lua"))
    end
    assert(not self.error)
    local app=assert(self:unpackRelease(raw))
    local installer,start=app.bundle()
    setmetatable(self,installer)
    assert(self:accepts(app))
    self.version=app.version
    return self,start
end

return Boot
