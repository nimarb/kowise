local sha256=require("ffi/sha2").sha256
local Updates={}
Updates.__index=Updates

-- Numeric ordering, stable releases only. Each component fits four digits.
local function versionNumber(version)
    local a,b,c=version:match("^(%d+)%.(%d+)%.(%d+)$")
    if not c or #a>4 or #b>4 or #c>4 then return end
    if ("%d.%d.%d"):format(a,b,c)~=version then return end
    return (tonumber(a)*10000+tonumber(b))*10000+tonumber(c)
end

function Updates:accepts(app)
    local version=versionNumber(app.version)
    return app.schema=="3" and version and version>versionNumber(self.version)
end

local function writePending(path,body)
    local ffi=require("ffi")
    require("ffi/posix_h")
    local util=require("ffi/util")
    local name=path..".XXXXXX"
    local tmp=ffi.new("char[?]",#name+1,name)
    local fd=ffi.C.mkstemps(tmp,0)
    assert(fd>=0)
    local ok=ffi.C.write(fd,body,#body)==#body and util.fsyncOpenedFile(fd,true)
    local file=ffi.string(tmp)
    if ffi.C.close(fd)~=0 or not ok or not os.rename(file,path) then
        os.remove(file)
        error("Update write failed")
    end
end

function Updates:offer(raw)
    if self.error then return nil,self.error end
    if self.pending or self.candidateDigest then return nil,"Restart KOReader to finish the update." end
    local app,err=self:unpackRelease(raw)
    if not app then return nil,err or "KOWise could not verify the update." end
    if app.version==self.version then return nil,"No newer signed update found." end
    if not self:accepts(app) then return nil,"Older or incompatible update rejected." end
    self.offerDigest=sha256(raw)
    return app.version
end

function Updates:stage(raw)
    assert(not self.error and not self.pending and not self.candidateDigest)
    assert(sha256(raw)==self.offerDigest)
    local path=self.root.."/update.pending"
    writePending(path,raw)
    -- After rename the file may be visible even if the directory flush fails.
    local ok=pcall(function()
        assert(require("ffi/util").fsyncDirectory(path))
        assert(self.read(path,#raw)==raw)
    end)
    if not ok then
        self.error="Update status uncertain. Restart KOReader and check the installed version."
        error(self.error)
    end
    self.pending=true
end

-- A crash leaves update.starting behind. Only update.pending triggers a launch.
local function consume(self)
    local pending=self.root.."/update.pending"
    local starting=self.root.."/update.starting"
    local ok,_,errno=os.rename(pending,starting)
    if not ok and errno==2 then return end -- No pending file.
    assert(ok and require("ffi/util").fsyncDirectory(starting))
    local raw=self.read(starting,self.limit)
    local app=assert(self:unpackRelease(raw))
    assert(self:accepts(app))
    self.candidateDigest=sha256(raw)
    self.version=app.version
    return app.bundle
end

function Updates:boot()
    if self.error then return end
    local ok,bundle=pcall(consume,self)
    if ok then return bundle end
    self.warning="KOWise update did not start. Returned to the previous version."
end

function Updates:ready()
    local digest=self.candidateDigest
    if not digest then return end
    self.candidateDigest=nil
    local ok=pcall(function()
        local path=self.root.."/update.starting"
        assert(sha256(self.read(path,self.limit))==digest)
        local current=self.root.."/update.current"
        assert(os.rename(path,current))
        assert(require("ffi/util").fsyncDirectory(current))
    end)
    if not ok then
        self.error="Could not confirm the update. Restart KOReader and check storage."
        self.warning=self.error
    end
end

function Updates:launch(start)
    local candidate=self:boot()
    if not candidate then return start(self) end

    -- Only the chosen app registers modules. Its updater handles the next release.
    local installer,launch=candidate()
    setmetatable(self,installer)
    return launch(self)
end

return Updates
