local Options=require("kowise/options")
local Settings=require("kowise/settings")
local Sources=require("kowise/sources")
local locations=Options.locations
local order={"new","feed","later","archive","shortlist","all"}

local function namedView(name,view)
    local tab=Settings.view(view)
    tab.name=name
    tab.location=tab.location or "all"
    return tab
end

local function tabView(tab)
    local v=Settings.view(tab)
    v.tab=tab.name
    return v
end

local function plain(v)
    return not (v.tag or v.query or v.preset or v.scope or v.category or v.ready)
end

local function indexOf(tabs,name)
    for i,tab in ipairs(tabs) do
        if tab.name==name then return i end
    end
end

local function copyTabs(w)
    return {unpack(w.catalog.config.library.tabs)}
end

return function(Browser,row,filters,presets)
    local function description(t)
        if plain(t) and t.name==locations[t.location] and not t.sort then
            return t.location=="all" and "Library without Feed" or "Reader location"
        end
        local labels={locations[t.location]}
        if t.preset then labels[#labels+1]=presets[t.preset] or t.preset end
        if t.ready then labels[#labels+1]="Downloaded" end
        if t.tag then labels[#labels+1]="#"..t.tag end
        if t.category then labels[#labels+1]=t.category end
        if t.query then labels[#labels+1]="“"..t.query.."”" end
        if t.sort then labels[#labels+1]=Options.sorts[t.sort]..(t.reverse and " (reversed)" or "") end
        return table.concat(labels,", ")
    end

    function Browser:currentTab(v)
        local tabs=self.catalog.config.library.tabs
        if v.tab then return tabs[indexOf(tabs,v.tab)] end
        for _,tab in ipairs(tabs) do
            if tab.location==v.location and plain(tab) then return tab end
        end
    end

    function Browser:matchesTab(v,tab)
        if not tab or v.location~=tab.location then return false end
        return v.preset==tab.preset and v.scope==tab.scope and v.category==tab.category
            and v.tag==tab.tag and v.query==tab.query and (not v.query or v.within==tab.within)
            and (v.ready or false)==(tab.ready or false)
    end

    function Browser:restoreTab(previous)
        local origin=previous and (previous.previousSearch or previous)
        self.tabAnchors=origin and origin.tabAnchors or {}
        local config=self.catalog.config
        local first=config.library.tabs[1]
        local tab=previous and self:currentTab(previous)
        if not previous and not config.customTabs then
            local selected=Sources.selected(config.source)
            if not selected[first.location] then
                return self:applyOrder({location=config.source=="feed" and "feed" or "all"})
            end
        end
        -- Returning from the reader keeps the exact result set for the open article.
        if previous and previous.anchor and (tab or not previous.tab) then
            -- A temporary search can have a different sort from the underlying tab.
            if previous.query then self.view=previous return end
            return self:applyOrder(previous)
        end
        local view=tabView(tab or first)
        view.anchor=self.tabAnchors[view.tab]
        if self:matchesTab(previous,tab) then view.page=previous.page end
        self:applyOrder(view)
    end

    function Browser:selectTab(tab)
        local view=tabView(tab)
        view.anchor=self.tabAnchors[tab.name]
        self:setView(view)
    end

    function Browser:saveTabOrder(v,sort,reverse)
        local config=self.catalog.config
        local tab=self:currentTab(v)
        if tab and not self:matchesTab(v,tab) then return end
        if tab and config.customTabs then
            local tabs=copyTabs(self)
            local updated=namedView(tab.name,tab)
            updated.sort,updated.reverse=sort,reverse
            tabs[indexOf(tabs,tab.name)]=updated
            config:saveTabs(tabs)
        else
            config:saveEntry("sort_orders",self:key(v),{sort=sort,reverse=reverse})
        end
    end

    function Browser:hiddenLocations(rows)
        for _,loc in ipairs(order) do
            if not self:currentTab({location=loc}) then
                local label=loc=="shortlist" and "Shortlist location" or locations[loc]
                rows[#rows+1]=row(label,"Open without adding a tab",function()self:setView({location=loc})end)
            end
        end
    end

    -- Return to the tab list for successive edits, or straight to the library
    -- when the editor was opened by holding a tab or pinning a filter.
    local function finish(w)
        if w.mode=="libraryTabs" then return w:rebuild() end
        for i=#w.stack,1,-1 do
            if w.stack[i][1]=="libraryTabs" then
                while #w.stack>i do table.remove(w.stack) end
                return w:onBack()
            end
        end
        w:home()
    end

    local function activate(w,tab)
        local v=tabView(tab)
        v.anchor=w.tabAnchors[tab.name]
        w:applyOrder(v)
    end

    local function install(w,index,tab,pin)
        local tabs=copyTabs(w)
        local old=tabs[index]
        local function save(name)
            name=name:match("^%s*(.-)%s*$")
            if name=="" then return end
            local existing=indexOf(tabs,name)
            if existing and existing~=index then return w.host:notice("That tab name is already in use.") end
            tab.name=name
            tabs[index]=tab
            w.catalog.config:saveTabs(tabs)
            if old then w.tabAnchors[old.name]=nil end
            if pin or (old and old.name==w.view.tab) then activate(w,tab) end
            finish(w)
        end
        local existing=indexOf(tabs,tab.name)
        if existing and existing~=index then
            local n=2
            while indexOf(tabs,tab.name.." "..n) do n=n+1 end
            return w:input("Name tab",tab.name.." "..n,save)
        end
        if pin then return w:input("Name tab",tab.name,save) end
        save(tab.name)
    end

    function Browser:pinTab()
        local v=self.view
        local name=v.query or (v.tag and "#"..v.tag) or v.category or presets[v.preset]
            or v.ready and "Downloaded" or locations[v.location] or "All"
        local tab=namedView(name,v)
        local count=#self.catalog.config.library.tabs
        if count==Options.maxTabs then return self:push("replaceTab",tab) end
        install(self,count+1,tab,true)
    end

    function Browser:replaceTab(tab)
        local rows={}
        for i,old in ipairs(self.catalog.config.library.tabs) do
            rows[i]=row(i..". "..old.name,description(old),function()install(self,i,tab,true)end)
        end
        return "Replace which tab?",rows
    end

    function Browser:libraryTabs()
        local tabs=self.catalog.config.library.tabs
        local rows={}
        for i,tab in ipairs(tabs) do
            rows[i]=row(i..". "..tab.name,description(tab),function()self:push("editTab",i)end)
        end
        if #tabs<Options.maxTabs then
            rows[#rows+1]=row("Add tab","Choose a location, filter, tag or view",function()
                self:push("tabChoices",#tabs+1)
            end)
        end
        rows[#rows+1]=row("Restore default tabs","Inbox, Feed, Later, Archive, All",function()
            self.host:confirm("Replace your tabs with the five defaults? My views and sync settings stay unchanged.",function()
                local defaults=Settings.defaultTabs()
                self.catalog.config:saveTabs(defaults)
                self.tabAnchors={}
                activate(self,self:currentTab({location=self.view.location}) or defaults[1])
                self:rebuild()
            end)
        end)
        return "Library tabs",rows
    end

    function Browser:editTab(index)
        local tabs=copyTabs(self)
        local tab=tabs[index]
        local function rename()
            self:input("Rename tab",tab.name,function(name)
                name=name:match("^%s*(.-)%s*$")
                if name=="" or name==tab.name then return end
                if indexOf(tabs,name) then return self.host:notice("That tab name is already in use.") end
                tabs[index]=namedView(name,tab)
                self.catalog.config:saveTabs(tabs)
                self.tabAnchors[name],self.tabAnchors[tab.name]=self.tabAnchors[tab.name],nil
                if self.view.tab==tab.name then self.view.tab=name end
                finish(self)
            end)
        end
        local function move(to)
            tabs[index],tabs[to]=tabs[to],tab
            self.catalog.config:saveTabs(tabs)
            finish(self)
        end
        local rows={
            row("Replace with",description(tab),function()self:push("tabChoices",index)end),
            row("Rename","Change the label on the tab bar",rename),
        }
        if index>1 then rows[#rows+1]=row("Move left",nil,function()move(index-1)end) end
        if index<#tabs then rows[#rows+1]=row("Move right",nil,function()move(index+1)end) end
        if #tabs>1 then
            rows[#rows+1]=row("Remove tab","Keep articles and sync settings",function()
                self.host:confirm("Remove “"..tab.name.."” from the tab bar?",function()
                    table.remove(tabs,index)
                    self.catalog.config:saveTabs(tabs)
                    self.tabAnchors[tab.name]=nil
                    if self.view.tab==tab.name then activate(self,tabs[index] or tabs[#tabs]) end
                    finish(self)
                end)
            end)
        end
        return "Edit "..tab.name,rows
    end

    function Browser:tabChoices(index)
        local function choose(name,v) install(self,index,namedView(name,v)) end
        local rows={
            row("Locations","Inbox, Feed, Later, Archive, Shortlist or All",function()self:push("tabLocations",choose)end),
            row("Filters","Downloaded, In progress, Quick reads and more",function()self:push("tabFilters",choose)end),
            row("Tags","Choose a Reader tag",function()
                self:push("tags",{title="Choose tag",choose=function(tag)
                    choose("#"..tag,{tag=tag,sort="saved"})
                end})
            end),
            row("My views","Use a copy of a saved view",function()self:push("savedViews",choose)end),
        }
        return self.catalog.config.library.tabs[index] and "Replace with" or "Add tab",rows
    end

    function Browser:tabLocations(choose)
        local rows={}
        for i,loc in ipairs(order) do
            rows[i]=row(locations[loc],loc=="shortlist" and "Reader’s Shortlist location" or nil,
                function()choose(locations[loc],{location=loc})end)
        end
        return "Locations",rows
    end

    function Browser:tabFilters(choose)
        local rows={}
        for i,item in ipairs(filters) do
            local key,label,hint,sort=unpack(item)
            rows[i]=row(label,hint,function()choose(label,{preset=key,sort=sort})end)
        end
        return "Filters",rows
    end
end
