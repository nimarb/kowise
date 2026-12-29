-- Only explicit edits go into the JSON. Resolve defaults once per change.
local Options=require("kowise/options")
local Sources=require("kowise/sources")
local Settings={}
Settings.__index=Settings

local function object(t)
    return type(t)=="table" and (getmetatable(t) or {}).__jsontype~="array"
end
local function copy(t)
    local result=setmetatable({},{__jsontype="object"})
    if object(t) then for key,v in pairs(t) do result[key]=v end end
    return result
end
function Settings.validToken(s)
    return type(s)=="string" and #s>0 and #s<=512 and s~="YOUR_READWISE_ACCESS_TOKEN" and not s:find("[%s%c]")
end

function Settings:apply(data)
    if object(data.reading) then
        for _,key in ipairs({"compact","large_text","continue_reading","swipe_left","swipe_right"}) do
            data.reading[key]=nil
        end
    end
    if object(data.sync) then
        data.sync.upload_edits,data.sync.upload_highlights=nil,nil
    end
    self.data=data
    self.token=Settings.validToken(data.token) and data.token or nil
    self.library,self.downloads=copy(data.library),copy(data.downloads)
    self.reading,self.sync=copy(data.reading),copy(data.sync)
    if self.invalid or self.sync.local_changes~=nil and type(self.sync.local_changes)~="boolean" then
        self.sync.local_changes=false
    end
    self.reading.finish_tag=Options.tagName(self.reading.finish_tag)
    if type(self.reading.font)~="string" or self.reading.font:find("%c") then self.reading.font="" end
    for key,rule in pairs(Options.flags) do
        local group=self[rule.group]
        if type(group[key])~="boolean" then group[key]=rule.default==true end
    end
    for key,rule in pairs(Options.limits) do
        local group=self[rule.group]
        if not Options.validLimit(key,group[key]) then group[key]=rule.default end
    end
    local lib=self.library
    for _,key in ipairs({"swipe_left","swipe_right"}) do
        if not Options.swipes[lib[key]] then lib[key]="page" end
    end
    if not Options.tabs[lib.layout] then lib.layout="triage" end
    local tabs=Settings.readTabs(lib.tabs)
    self.customTabs=tabs~=nil
    lib.tabs=tabs or Settings.defaultTabs(lib.layout)
    if not Options.feedModes[lib.feed_mode] then lib.feed_mode="triage" end
    -- Retired fixed lists must not start downloading the entire active library.
    if self.downloads.selection=="trip" then self.downloads.selection="manual" end
    if not Options.scopes[self.downloads.selection] then self.downloads.selection="active" end
    lib.index_article_text=lib.index_article_text==true
    self.source=Sources.fromList(lib.locations)
    lib.sort_orders,lib.saved_views=copy(lib.sort_orders),copy(lib.saved_views)
end

local limit=1024*1024
local function read(path)
    local file,_,errno=io.open(path,"rb")
    if not file then return nil,errno==2 end
    -- Portable settings contain tokens and preferences, never document data.
    local raw=file:read(limit+1)
    file:close()
    return raw,raw~=nil and #raw<=limit
end

function Settings.open(path,starter)
    local self=setmetatable({path=path},Settings)
    local data={}
    if path then
        local raw,ok=read(path)
        -- Only a missing settings file permits first-install setup.
        local installing=starter and ok and not raw
        if installing then raw,ok=read(starter) end
        if ok and raw then
            local text=raw:gsub("^\239\187\191","")
            data=not text:find("%z") and require("rapidjson").decode(text)
        end
        if not ok or not object(data) then
            local name=installing and "kowise.koplugin/kowise.json" or "settings/kowise.json"
            self.invalid="Could not read "..name..". Check the JSON on your computer and restart KOReader. The file was left unchanged."
        elseif installing and raw and not os.rename(starter,path) then
            self.invalid="Could not move kowise.koplugin/kowise.json to settings/kowise.json. Move it manually and restart KOReader."
        end
        self.raw=raw
    end
    self:apply(self.invalid and {} or data)
    return self
end

function Settings:save(data)
    assert(not self.invalid,self.invalid)
    if self.path then
        local latest,readable=read(self.path)
        assert(readable and latest==self.raw,"Kowise settings changed on disk")
        local raw=assert(require("rapidjson").encode(data,{pretty=true,sort_keys=true})).."\n"
        local util=require("ffi/util")
        assert(#raw<=limit,"Kowise settings too large")
        -- Exclusive creation with mode 0600 where supported. Never follow a
        -- pre-existing temporary link or reopen the file by name to write.
        local ffi=require("ffi")
        require("ffi/posix_h")
        local template=self.path..".tmp.XXXXXX"
        local buf=ffi.new("char[?]",#template+1,template)
        local fd=ffi.C.mkstemps(buf,0)
        assert(fd>=0,"Could not create temporary settings")
        local tmp=ffi.string(buf)
        local ok=ffi.C.write(fd,raw,#raw)==#raw and util.fsyncOpenedFile(fd,true)
        if ffi.C.close(fd)~=0 or not ok or not os.rename(tmp,self.path) then
            os.remove(tmp)
            error("Could not save Kowise settings")
        end
        util.fsyncDirectory(self.path)
        self.raw=raw
    end
    self:apply(data)
end

function Settings:set(group,key,value)
    local data=copy(self.data)
    data[group]=copy(data[group])
    data[group][key]=value
    self:save(data)
end

function Settings:setToken(token)
    assert(Settings.validToken(token))
    if token==self.token then return end
    local data=copy(self.data)
    data.token=token
    if self.token then
        data.sync=copy(data.sync)
        data.sync.local_changes,data.sync.reading_position=false,false
    end
    self:save(data)
end

-- Keep page numbers, document IDs and screen geometry out of saved views.
function Settings.view(v)
    local view={}
    for _,key in ipairs({"location","preset","category","tag","query","within"}) do
        if type(v[key])=="string" then view[key]=v[key] end
    end
    if Options.scopes[v.scope] then view.scope=v.scope end
    if Options.sorts[v.sort] then view.sort=v.sort end
    if type(v.ready)=="boolean" then view.ready=v.ready end
    if type(v.reverse)=="boolean" then view.reverse=v.reverse end
    if view.location=="inbox" then view.location="new" end
    return view
end

function Settings.defaultTabs(layout)
    local tabs={}
    for i,loc in ipairs(Options.tabs[layout or "triage"]) do
        tabs[i]={name=Options.locations[loc],location=loc}
    end
    return tabs
end

-- A tab is a named view. Only its display name identifies it locally.
function Settings.readTabs(list)
    if type(list)~="table" or #list<1 or #list>Options.maxTabs then return end
    local tabs,seen={},{}
    for i,t in ipairs(list) do
        if not object(t) or type(t.name)~="string" then return end
        local name=t.name:match("^%s*(.-)%s*$")
        local view=Settings.view(t)
        if name=="" or seen[name] or not Options.locations[view.location] then return end
        seen[name]=true
        view.name=name
        tabs[i]=view
    end
    return tabs
end

function Settings:saveTabs(list)
    local tabs=assert(Settings.readTabs(list))
    for _,tab in ipairs(tabs) do
        if tab.location=="new" then tab.location="inbox" end
    end
    self:set("library","tabs",tabs)
end

function Settings:saveEntry(key,name,value)
    local entries=copy(self.library[key])
    if key=="saved_views" and value then
        value=Settings.view(value)
        if value.location=="new" then value.location="inbox" end
    end
    entries[name]=value
    self:set("library",key,entries)
end

return Settings
