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
    write(template:gsub("YOUR_READWISE_ACCESS_TOKEN","from-pc"),starter)
    local cfg=boot()
    eq(cfg.token,"from-pc")
    eq(io.open(starter,"rb"),nil)
    cfg:set("reading","compact",true)
    local before=read(saved)
    write(template,starter)
    cfg=boot()
    eq(cfg.token,"from-pc")
    assert(cfg.reading.compact)
    eq(read(saved),before)
    write("{",saved)
    assert(boot().invalid)
    eq(read(saved),"{")
    eq(read(starter),template)
    assert(os.remove(saved))
    assert(os.remove(starter))
end)

test("the unchanged starter leaves sign-in optional and accepts a token later",function()
    local starter=path..".default"
    local saved=path..".installed"
    write(template,starter)
    local cfg=Settings.open(saved,758,starter)
    assert(not cfg.invalid and not cfg.token)
    eq(cfg.library.preview_limit,100)
    eq(cfg.data.token,"YOUR_READWISE_ACCESS_TOKEN")
    for key in pairs(cfg.data) do eq(key,"token") end
    cfg:setToken("entered-on-device")
    eq(Settings.open(saved,758,starter).token,"entered-on-device")
end)

test("a broken starter stays editable and a failed move never uses an unsaved token",function()
    local starter=path..".starter"
    local saved=path..".new"
    write("{",starter)
    local cfg=Settings.open(saved,758,starter)
    assert(cfg.invalid and not cfg.token)
    eq(read(starter),"{")
    eq(io.open(saved,"rb"),nil)
    write('{"token":"from-pc"}',starter)
    cfg=Settings.open(saved.."/missing/kowise.json",758,starter)
    assert(cfg.invalid and not cfg.token)
    eq(read(starter),'{"token":"from-pc"}')
end)

test("the example and a prefilled starter keep device defaults after a UI edit",function()
    local prefilled="\239\187\191"..template:gsub("YOUR_READWISE_ACCESS_TOKEN","test-only")
    for _,raw in ipairs({read("kowise.json.example"),prefilled}) do
        write(raw)
        local cfg=Settings.open(path,758)
        assert(not cfg.invalid)
        eq(cfg.token,raw==prefilled and "test-only" or nil)
        eq(cfg.source,"new")
        eq(cfg.library.preview_limit,100)
        eq(cfg.downloads.per_sync,5)
        cfg:set("downloads","inline_images",false)
        cfg=Settings.open(path,1264)
        eq(cfg.library.preview_limit,100)
        eq(cfg.downloads.per_sync,10)
        assert(cfg.downloads.covers and not cfg.downloads.inline_images)
        assert(not cfg.sync.upload_edits and not cfg.sync.upload_highlights and not cfg.sync.reading_position)
    end
end)

test("only explicit choices travel with JSON, and switching tokens resets uploads",function()
    write([[{"token":"pc-test","library":{"locations":["later","archive"],"layout":"classic",
        "index_article_text":true,"sort_orders":{"later":{"sort":"saved","reverse":true}}},
        "downloads":{"external":false,"article_mb":8.5,"selection":"manual"},
        "sync":{"offline":true,"upload_edits":true,"upload_highlights":true,"reading_position":true}}]])
    local cfg=Settings.open(path,758)
    local c=Catalog.open(":memory:",false,cfg)
    eq(cfg.source,"later,archive")
    eq(cfg.downloads.selection,"manual")
    eq(cfg.downloads.article_mb,8.5)
    if c:hasFTS() then c.db:query("SELECT rowid FROM article_index LIMIT 1") end
    local w=helpers.widget(c,helpers.files(c))
    assert(w.view.location=="later" and w.view.sort=="saved" and w.view.reverse)
    w:push("sort")
    helpers.display.paint(w)
    helpers.display.tap(w,"Title")
    cfg:saveEntry("saved_views","Weekend",{location="new",tag="news",page=3,anchor="private-id",size=5})
    cfg:set("library","preview_limit",21)
    eq(#c.db:query("SELECT key FROM device_state"),0)
    local raw=read()
    assert(not raw:find("private",1,true))
    c:saveState("last_sync",{cursor="private-cursor"})
    eq(read(),raw)
    c:close()
    cfg=Settings.open(path,1264)
    local view=cfg.library.saved_views.Weekend
    assert(view.location=="inbox" and view.tag=="news" and not view.page and not view.size)
    eq(cfg.library.preview_limit,21)
    eq(cfg.downloads.per_sync,10)
    eq(cfg.library.sort_orders.later.sort,"title")
    cfg:setToken("pc-test")
    assert(cfg.sync.upload_edits and cfg.sync.upload_highlights and cfg.sync.reading_position)
    cfg:setToken("another-test")
    cfg=Settings.open(path)
    eq(cfg.token,"another-test")
    assert(not cfg.sync.upload_edits and not cfg.sync.upload_highlights and not cfg.sync.reading_position)
    assert(cfg.sync.offline and not cfg.downloads.external)
end)

test("invalid files stay untouched and invalid limits and upload flags fall back safely",function()
    for _,raw in ipairs({"","[]","null","return {token='test'}",'{"token":',
            '{"sync":{"upload_edits":true}}\0garbage','{"sync":{"upload_edits":true "offline":false}}'}) do
        write(raw)
        local cfg=Settings.open(path)
        assert(cfg.invalid and not cfg.token and not cfg.sync.upload_edits)
        assert(not pcall(cfg.set,cfg,"reading","compact",true))
        eq(read(),raw)
    end
    write([[{"library":{"preview_limit":-1,"locations":["unknown"]},"downloads":{"article_mb":999},
        "sync":{"upload_edits":"true","upload_highlights":1,"reading_position":null}}]])
    local cfg=Settings.open(path,758)
    eq(cfg.library.preview_limit,100)
    eq(cfg.source,"new")
    eq(cfg.downloads.article_mb,7.5)
    assert(not cfg.sync.upload_edits and not cfg.sync.upload_highlights and not cfg.sync.reading_position)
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
    eq(io.open(path..".tmp","rb"),nil)
    eq(cfg.token,"before")
    eq(read(),original)
    write('{"token":"edited"}')
    assert(not pcall(cfg.set,cfg,"reading","large_text",true))
    eq(Settings.open(path).token,"edited")
end)

test("oversized settings fail closed and saves leave unrelated temporary files alone",function()
    local raw='{"token":"test","sync":{"upload_edits":true}}'..string.rep(" ",1024*1024)
    write(raw)
    local cfg=Settings.open(path)
    assert(cfg.invalid and not cfg.token and not cfg.sync.upload_edits)
    assert(not pcall(cfg.setToken,cfg,"other"))
    eq(read(),raw)
    write("{}",path)
    write("keep",path..".tmp")
    cfg=Settings.open(path)
    cfg:setToken("saved")
    eq(Settings.open(path).token,"saved")
    eq(read(path..".tmp"),"keep")
    assert(not pcall(cfg.set,cfg,"reading","finish_tag",string.rep("a",1024*1024)))
    eq(Settings.open(path).token,"saved")
end)

test("portable tabs retain filter settings but exclude article IDs and geometry",function()
    write([[{"library":{"layout":"classic","locations":["inbox","feed"]}}]])
    local cfg=Settings.open(path)
    eq(#cfg.library.tabs,4)
    cfg:saveTabs({{name="Weekends",location="new",tag="walk",query="field",sort="title",
        reverse=true,ready=true,anchor="private",page=4,size=5,tab="Inbox"}})
    local raw=read()
    assert(not raw:find("private",1,true))
    cfg=Settings.open(path)
    eq(cfg.source,"new,feed")
    eq(#cfg.library.tabs,1)
    local t=cfg.library.tabs[1]
    eq(cfg.data.library.tabs[1].location,"inbox")
    eq(t.location,"new")
    eq(t.name,"Weekends")
    assert(t.tag=="walk" and t.query=="field" and t.ready and t.reverse and t.sort=="title")
    assert(not t.page and not t.anchor and not t.size and not t.tab)
    for _,bad in ipairs({'[]','[null]','[{"name":"Bad","location":"invalid"}]',
        '[{"name":"Same","location":"all"},{"name":"Same","location":"later"}]'}) do
        write('{"library":{"tabs":'..bad..'}}')
        cfg=Settings.open(path)
        eq(#cfg.library.tabs,5)
        eq(cfg.library.tabs[1].name,"Inbox")
    end
end)
