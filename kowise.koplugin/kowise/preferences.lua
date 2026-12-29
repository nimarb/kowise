local Options=require("kowise/options")
local Sources=require("kowise/sources")
return function(Browser,row,checkbox,locations,sourceText,scopes)
    function Browser:layout()
        local rows={}
        for _,option in ipairs({
            {"triage","Triage","Inbox, Later, Archive, Feed, All"},
            {"classic","Classic","Later, Archive, Feed, All"},
            {"shortlist","Shortlist","Later, Shortlist, Archive, Feed, All"},
        }) do
            rows[#rows+1]=row(option[2],option[3],function()
                self.catalog.config:set("library","layout",option[1])
                self:setView({location=option[1]=="triage" and "new" or "later"})
            end)
        end
        return "Library layout",rows
    end

    function Browser:editLimit(library)
        local c=self.catalog
        local key=library and "preview_limit" or "per_sync"
        local rule=Options.limits[key]
        self:input(rule.prompt,tostring(c.config[rule.group][key]),function(s)
            local n=tonumber(s)
            if not s:match("^%s*%d+%s*$") or not Options.validLimit(key,n) then
                self.host:notice("Enter a whole number from 0 to 1000000.")
                return
            end
            local function apply()
                if self.host.transfer then self.host:pauseTransfer() end
                c.config:set(rule.group,key,n)
                self:rebuild()
            end
            if library and n==0 then self.host:notice("Use Advanced → Full inventory to remove the article limit.")
            else apply() end
        end,"number")
    end

    function Browser:sources(selected)
        local rows={}
        local names=Sources.list(selected)
        local all=true
        for _,loc in ipairs(Sources.library) do all=all and selected[loc]==true end
        rows[#rows+1]=checkbox(all,"All locations","Whole library · Feed is separate",function()
            for _,loc in ipairs(Sources.library) do selected[loc]=not all end
            self:rebuild()
        end)
        for _,loc in ipairs(Sources.order) do
            rows[#rows+1]=checkbox(selected[loc],locations[loc],nil,function()
                selected[loc]=not selected[loc]
                self:rebuild()
            end)
        end
        rows[#rows+1]=row("Apply",#names>0 and "Up to "..self.catalog.config.library.preview_limit.." previews per list on next sync" or "Select at least one location",function()
            if #names==0 then self.host:notice("Select at least one location.") return end
            if self.host.transfer then self.host:pauseTransfer() end
            self.catalog.config:set("library","locations",names)
            if self.view.location and not selected[self.view.location] and not self.view.preset then
                self.view.location,self.view.page,self.view.anchor="all",1,nil
            end
            self:onBack()
        end)
        return "Load from",rows
    end

    local function addFlag(w,rows,key)
        local rule=Options.flags[key]
        local c=w.catalog
        local enabled=c.config[rule.group][key]
        local hint=rule[2]
        if key=="inline_images" or key=="covers" then
            if not c.config.downloads.external then hint="Paused · allow external downloads first"
            elseif c.config.downloads.images_mb==0 then hint="Paused · increase image budget in Storage" end
        end
        local function apply()
            if w.host.transfer and (rule.group~="reading" or key=="simplify_formatting") then
                w.host:pauseTransfer()
            end
            c.config:set(rule.group,key,not enabled)
            w.compact,w.large=c.config.reading.compact,c.config.reading.large_text
            w:rebuild()
        end
        rows[#rows+1]=checkbox(enabled,rule[1],hint,function()
            if rule[3] and not enabled then w.host:confirm(rule[3],apply) else apply() end
        end)
    end

    function Browser:settings()
        local rows={}
        local function section(title,sub,mode)
            rows[#rows+1]=row(title,sub,function()self:push(mode)end)
        end
        rows[1]=row("Reader access token",self.host:hasToken() and "Configured · change profile"
            or "Enter here or use settings/kowise.json",function()
            self:input("Readwise token · save locally","",function(s)
                if s:match("%S") then self.host:setToken(s:match("^%s*(.-)%s*$"),self) end
            end,"password")
        end)
        section("Library","Previews, sources, layout and Feed mode","librarySettings")
        section("Downloads","Selection, storage and images","downloadSettings")
        section("Reading","Formatting, size, gestures and auto-archive","readingSettings")
        section("Sync","Offline mode, uploads and position","syncSettings")
        section("Advanced","Full inventory, external access and search","advanced")
        return "Settings",rows
    end
    function Browser:librarySettings()
        local c=self.catalog
        local cap=c.config.library.preview_limit
        local rows={row(Options.limits.preview_limit.title,cap>0 and cap.." for Library and "..cap.." for Feed" or "Full inventory",
            function()self:editLimit(true)end)}
        if cap>0 then
            rows[#rows+1]=row("Load from",sourceText(c.config.source),function()
                self:push("sources",Sources.selected(c.config.source))
            end)
        end
        rows[#rows+1]=row("Library layout",Options.layouts[c.config.library.layout],
            function()self:push("layout")end)
        rows[#rows+1]=row("Feed mode",Options.feedModes[c.config.library.feed_mode],
            function()self:push("feedMode")end)
        return "Library",rows
    end
    function Browser:feedMode()
        local function choice(mode,hint)
            return row(Options.feedModes[mode],hint,function()
                if self.catalog.config.library.feed_mode~=mode then
                    if self.host.transfer then self.host:pauseTransfer() end
                    self.catalog.config:set("library","feed_mode",mode)
                end
                self:onBack()
            end)
        end
        return "Feed mode",{
            choice("triage","Tap for actions · download manually"),
            choice("read","Tap to download and open · sync Feed previews"),
        }
    end
    function Browser:downloadSettings()
        local c=self.catalog
        local limit=c.config.downloads.per_sync
        local rows={
            row(Options.limits.per_sync.title,limit==0 and "All selected" or "Up to "..limit.." new copies",
                function()self:editLimit(false)end),
            row("Download selection",scopes[c.config.downloads.selection],function()self:push("selection")end),
            row("Storage","Budget, file limits and cleanup",function()self:push("storage")end),
        }
        addFlag(self,rows,"covers")
        addFlag(self,rows,"inline_images")
        return "Downloads",rows
    end
    function Browser:readingSettings()
        local rows={}
        local config=self.catalog.config
        local tag=config.reading.finish_tag
        addFlag(self,rows,"simplify_formatting")
        addFlag(self,rows,"auto_archive")
        rows[#rows+1]=row("Tag finished articles",tag~="" and "#"..tag or "Off · add a tag when marked Finished",function()
            self:push("tags",{title="Tag finished articles",clear=tag~="",choose=function(name)
                config:set("reading","finish_tag",name)
                self:onBack()
            end})
        end)
        for _,key in ipairs({"compact","large_text","continue_reading"}) do addFlag(self,rows,key) end
        for _,key in ipairs({"swipe_left","swipe_right"}) do
            rows[#rows+1]=row(key=="swipe_left" and "Swipe left" or "Swipe right",
                Options.swipes[self.catalog.config.reading[key]],function()self:push("swipes",key)end)
        end
        return "Reading",rows
    end
    function Browser:swipes(key)
        local rows={}
        for _,action in ipairs({"page","archive","later","download"}) do
            rows[#rows+1]=checkbox(self.catalog.config.reading[key]==action,Options.swipes[action],
                action=="page" and "Default" or "Start on an article · arrows still turn pages",function()
                    self.catalog.config:set("reading",key,action)
                    self:onBack()
                end)
        end
        return key=="swipe_left" and "Swipe left" or "Swipe right",rows
    end
    function Browser:syncSettings()
        local rows={}
        for _,key in ipairs({"offline","upload_edits","upload_highlights","reading_position"}) do addFlag(self,rows,key) end
        return "Sync settings",rows
    end
    function Browser:advanced()
        local c=self.catalog
        local rows={row("Full inventory",c.config.library.preview_limit==0 and "On · tap to limit" or "Off · very large sync",function()
            if c.config.library.preview_limit==0 then self:editLimit(true) return end
            self.host:confirm("Load your entire Reader inventory on the next sync? The file download limit still applies.",function()
                if self.host.transfer then self.host:pauseTransfer() end
                c.config:set("library","preview_limit",0)
                self:rebuild()
            end)
        end)}
        addFlag(self,rows,"external")
        if c:hasFTS() then
            local n=c:indexStatus()
            rows[#rows+1]=row("Index article text",n.done.." of "..n.total.." indexed",function()
                self.host:confirm("Store extra text locally for offline search, including future downloads?",function()
                    self.host:start(self,"index")
                end)
            end)
        end
        return "Advanced",rows
    end
end
