-- No plugin directory on package.path. The signed app must supply every module.
local host=dofile("tests/host.lua")
local util=require("ffi/util")
package.loaded.version={getNormalizedCurrentVersion=function()return 202607010000 end}

local read,write=host.read,host.write
local root="kowise.koplugin"
package.loaded["kowise/atomic"]=dofile(root.."/kowise/atomic.lua")
local Boot=dofile(root.."/bootstrap.lua")
local function open()
    local store,start=Boot.open(root,"1.0.0")
    assert(not store.error,store.error)
    return store,start
end
local current=root.."/update.current"
local pending=root.."/update.pending"
local starting=root.."/update.starting"
local release,nextApp=read("release"),read("next")
local version=dofile(root.."/_meta.lua").version
local nextVersion=assert(arg[1])
local store=open()
assert(not store:boot())
assert(not store:offer(release:sub(1,-2)))
assert(not store:offer(release:sub(1,70).."X"..release:sub(72)))
assert(not store:offer(string.rep("x",store.limit+1)))
assert(not store:offer(read("future")))
assert(not store:offer(read("wrong-schema")))
assert(store:offer(release)==version)
assert(not pcall(store.stage,store,nextApp))
host.withFailedSync(function()
    assert(not pcall(store.stage,store,release))
end)
assert(not open():boot())
store:stage(release)
assert(not package.preload["kowise/transport"])
assert(open():boot()) -- simulated process death before init
store=open()
assert(not store:boot() and read(current)=="base\n" and read(starting)==release)
assert(store:offer(release)==version)
store:stage(release)
local start
store,start=open()
package.loaded["kowise/atomic"]=nil
local usbUpdater=store.offer
local plugin=store:launch(start):new{ui=host.ui()}
assert(read(current)==release and plugin.version==version)
assert(store.offer~=usbUpdater)
-- Further restarts and installs must work without the USB updater.
assert(os.remove(root.."/updater.lua"))
assert(require("kowise/migrations").current==3)
local check=require("kowise/update")
local dialog,restarts,requests=nil,0,0
local ui=package.loaded["ui/uimanager"]
function ui:show(widget) dialog=widget end
function ui:askForRestart() restarts=restarts+1 end
local message={new=function(_,widget)return widget end}
package.loaded["ui/widget/confirmbox"]=message
package.loaded["ui/widget/infomessage"]=message
local config={sync={airplane_mode=true}}
function plugin:settings()return config end
function plugin:notice(text)self.last=text end
local transport=require("kowise/transport")
function transport.fetch(q,token)
    assert(q.op=="update" and not token and q.cap==store.limit)
    requests=requests+1
    if requests==1 then plugin:onSuspend() end
    return {code=200,body=nextApp}
end
check(plugin,store)
config.sync.airplane_mode=false
plugin.transfer={}
check(plugin,store)
assert(requests==0)
plugin.transfer=nil
check(plugin,store)
assert(requests==1 and not dialog and not store.pending)
check(plugin,store)
assert(dialog and dialog.ok_callback and not store.pending)
-- Checking does not write state. A later check can offer different signed bytes.
assert(open():offer(read("conflict"))==nextVersion)
assert(not pcall(store.stage,store,read("conflict")))
dialog.ok_callback()
assert(store.pending and restarts==1)
plugin.transfer={}
check(plugin,store)
assert(restarts==1 and requests==2 and plugin.last:match("Pause"))
plugin.transfer=nil
check(plugin,store)
assert(restarts==2 and requests==2)
local dirsync=util.fsyncDirectory
for _,invalid in ipairs({"","truncated",read("wrong-schema"),read("future"),release,string.rep("x",store.limit+1)}) do
    write(pending,invalid)
    store=open()
    assert(not store:boot() and store.warning and store.version==version)
    assert(not io.open(pending) and read(current)==release)
end

-- Failed flush after rename. The menu must report uncertainty.
store=open()
check(plugin,store)
util.fsyncDirectory=function(path)return path~=pending end
dialog.ok_callback()
util.fsyncDirectory=dirsync
assert(store.error and plugin.last==store.error and read(pending)==nextApp)
assert(restarts==2 and read(current)==release)

-- Failure to flush the move must not run a candidate.
store=open()
util.fsyncDirectory=function()return false end
assert(not store:boot() and store.warning and store.version==version)
store:ready()
util.fsyncDirectory=dirsync
assert(read(current)==release)

local function prepare()
    local s=open()
    assert(s:offer(nextApp)==nextVersion)
    s:stage(nextApp)
    return open()
end

store=prepare()
assert(store:boot() and store.version==nextVersion)
store=open()
host.withFailedSync(function()
    assert(not store:boot() and store.version==version)
    store:ready()
    assert(not store.error)
end)
assert(not store:offer(release))

-- Do not confirm if the file changed during init.
store=prepare()
assert(store:boot())
write(starting,"damaged")
store:ready()
assert(store.error and read(current)==release)

-- A post-rename sync failure is uncertain. Reopen to see what actually won.
store=prepare()
assert(store:boot())
util.fsyncDirectory=function(path)return path~=current end
store:ready()
util.fsyncDirectory=dirsync
assert(store.error and store.warning and open().version==nextVersion)
write(current,release)

-- KOReader can reuse the same plugin in ReaderUI after FileManager init failed.
store,start=prepare()
local retry=store:launch(start)
local fileManager=host.ui()
function fileManager.menu:registerToMainMenu() error("Menu unavailable") end
assert(not pcall(retry.new,retry,{ui=fileManager}))
local reader=host.ui()
reader.document={}
retry:new{ui=reader}
assert(read(current)==release)

-- Confirm only after initialization.
store,start=prepare()
local previousUpdater=store.offer
local app=store:launch(start)
assert(store.offer~=previousUpdater)
assert(read(current)==release)
local upgraded=app:new{ui=host.ui()}
assert(upgraded.version==nextVersion and read(current)==nextApp)
assert(transport.prepare({op="list"},"a").headers["User-Agent"]=="Kowise/"..nextVersion)
assert(not open():offer(release))
assert(not open():offer(read("conflict")))
assert(dofile(root.."/main.lua"):new{ui=host.ui()}.version==nextVersion)
write(pending,release)
store=open()
assert(not store:boot() and store.warning and read(current)==nextApp)

local function expectRecovery()
    local recovery=dofile(root.."/main.lua")
    assert(not recovery.onOpenKowise)
    dialog=nil
    recovery.ui={registerPostInitCallback=function(_,fn)fn()end}
    recovery:init()
    assert(dialog and dialog.text)
end
write(current,"partial")
expectRecovery()
assert(os.remove(current))
expectRecovery()
print("Signed updater replacement, interruption, downgrade and tamper checks passed")
