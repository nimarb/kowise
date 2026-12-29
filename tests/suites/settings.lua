local helpers=...
local test,eq=helpers.test,helpers.eq
local Settings=require("kowise/settings")
local Catalog=require("kowise/catalog")
local path=os.getenv("KOWISE_TMPDIR").."/portable.json"
local function write(raw,name)
    local file=assert(io.open(name or path,"wb"))
    assert(file:write(raw))
    assert(file:close())
end
local function read(name)
    local file=assert(io.open(name or path,"rb"))
    local raw=file:read("*a")
    file:close()
    return raw
end

local starterPath=os.getenv("KOWISE_STARTER")
local template=starterPath and read(starterPath) or '{"token":"YOUR_READWISE_ACCESS_TOKEN"}'

test("first use moves the prefilled plugin config once and reinstalls keep the saved settings",function()
    local root=require("datastorage"):getFullDataDir()
    local starter=root.."/kowise.json"
    local saved=root.."/settings/kowise.json"
    local function boot()
        local plugin=dofile("kowise.koplugin/main.lua")
        plugin.path=root
        return plugin:settings()
    end
    local packaged=require("rapidjson").decode(template)
    eq(packaged.token,"YOUR_READWISE_ACCESS_TOKEN")
    for key in pairs(packaged) do eq(key,"token") end
    local example=read("kowise.json.example")
    write("\239\187\191"..example:gsub("YOUR_READWISE_ACCESS_TOKEN","from-pc"),starter)
    local cfg=boot()
    eq(cfg.token,"from-pc")
    eq(io.open(starter,"rb"),nil)
    cfg:set("library","compact",true)
    local before=read(saved)
    write(template,starter)
    cfg=boot()
    eq(cfg.token,"from-pc")
    eq(read(saved),before)
    write("{",saved)
    assert(boot().invalid)
    eq(read(saved),"{")
    eq(read(starter),template)
    assert(os.remove(saved))

    write("{",starter)
    cfg=boot()
    assert(cfg.invalid and not cfg.token)
    eq(read(starter),"{")
    eq(io.open(saved,"rb"),nil)
    write('{"token":"from-pc"}',starter)
    cfg=Settings.open(saved.."/missing/kowise.json",starter)
    assert(cfg.invalid and not cfg.token)
    eq(read(starter),'{"token":"from-pc"}')
    assert(os.remove(starter))
end)

test("only explicit choices travel with JSON, and switching tokens resets uploads",function()
    write([[{"token":"pc-test","downloads":{"external":false},
        "sync":{"airplane_mode":true,"local_changes":true,"reading_position":true}}]])
    local cfg=Settings.open(path)
    local c=Catalog.open(":memory:",false,cfg)
    cfg:saveEntry("saved_views","Weekend",{location="new",tag="news",page=3,anchor="private-id",size=5})
    cfg:saveTabs({{name="Weekends",location="new",tag="walk",query="field",sort="title",
        reverse=true,ready=true,anchor="private",page=4,size=5,tab="Inbox"}})
    eq(#c.db:query("SELECT key FROM device_state"),0)
    local raw=read()
    assert(not raw:find("private",1,true))
    c:saveState("last_sync",{cursor="private-cursor"})
    eq(read(),raw)
    c:close()
    cfg=Settings.open(path)
    local view=cfg.library.saved_views.Weekend
    assert(view.location=="inbox" and view.tag=="news" and not view.page and not view.size)
    eq(#cfg.library.tabs,1)
    local t=cfg.library.tabs[1]
    eq(cfg.data.library.tabs[1].location,"inbox")
    eq(t.location,"new")
    eq(t.name,"Weekends")
    assert(t.tag=="walk" and t.query=="field" and t.ready and t.reverse and t.sort=="title")
    assert(not t.page and not t.anchor and not t.size and not t.tab)
    cfg:setToken("pc-test")
    assert(cfg.sync.local_changes and cfg.sync.reading_position)
    cfg:setToken("another-test")
    cfg=Settings.open(path)
    eq(cfg.token,"another-test")
    assert(not cfg.sync.local_changes and not cfg.sync.reading_position)
    assert(cfg.sync.airplane_mode and not cfg.downloads.external)
end)

test("invalid files stay untouched and invalid limits and upload flags fall back safely",function()
    local oversized='{"token":"test","sync":{"local_changes":true}}'..string.rep(" ",1024*1024)
    for _,raw in ipairs({oversized,"","[]","null","return {token='test'}",'{"token":',
            '{"sync":{"local_changes":true}}\0garbage','{"sync":{"local_changes":true "airplane_mode":false}}'}) do
        write(raw)
        local cfg=Settings.open(path)
        assert(cfg.invalid and not cfg.token and not cfg.sync.local_changes)
        assert(not pcall(cfg.set,cfg,"library","compact",true))
        eq(read(),raw)
    end
    write([[{"library":{"preview_limit":-1,"locations":["unknown"]},"downloads":{"article_mb":999},
        "sync":{"local_changes":"true","reading_position":null}}]])
    local cfg=Settings.open(path)
    local Options=require("kowise/options")
    assert(cfg.library.preview_limit>0 and Options.validLimit("preview_limit",cfg.library.preview_limit))
    assert(Options.validLimit("article_mb",cfg.downloads.article_mb))
    assert(not cfg.sync.local_changes and not cfg.sync.reading_position)
    for _,bad in ipairs({'[]','[null]','[{"name":"Bad","location":"invalid"}]',
        '[{"name":"Same","location":"all"},{"name":"Same","location":"later"}]'}) do
        write('{"library":{"tabs":'..bad..'}}')
        cfg=Settings.open(path)
        assert(not cfg.customTabs)
    end
end)

test("a failed save or a newer PC edit preserves the original settings",function()
    local original='{"token":"before"}'
    write(original)
    local cfg=Settings.open(path)
    local util=require("ffi/util")
    local fsync=util.fsyncOpenedFile
    util.fsyncOpenedFile=function()return false end
    local ok=pcall(cfg.setToken,cfg,"after")
    util.fsyncOpenedFile=fsync
    assert(not ok)
    write("keep",path..".tmp")
    assert(not pcall(cfg.set,cfg,"reading","finish_tag",string.rep("a",1024*1024)))
    eq(cfg.token,"before")
    eq(read(),original)
    write('{"token":"edited"}')
    assert(not pcall(cfg.set,cfg,"library","large_text",true))
    cfg=Settings.open(path)
    eq(cfg.token,"edited")
    cfg:setToken("saved")
    eq(Settings.open(path).token,"saved")
    eq(read(path..".tmp"),"keep")
end)
