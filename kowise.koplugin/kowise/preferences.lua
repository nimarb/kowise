local Options=require("kowise/options")
local Sources=require("kowise/sources")
return function(Browser,row,checkbox,locations,sourceText,scopes)
    function Browser:editLimit(key)
        local config=self.catalog.config
        local rule=Options.limits[key]
        local prompt=rule.prompt or rule.title.." (0 = all articles)"
        local pattern="^%s*(%d+)%s*$"
        local message="Enter a whole number from 0 to 1000000."
        if rule.max then
            local range=rule.min.."–"..rule.max.." MiB"
            pattern="^%s*(%d+[.,]?%d?)%s*$"
            message="Enter "..range.." with up to one decimal place."
            if key=="storage_mb" then range=range..", 0 = unlimited" end
            prompt=rule.title.." ("..range..")"
        end
        self:input(prompt,tostring(config[rule.group][key]),function(s)
            local number=s:match(pattern)
            local n=number and tonumber((number:gsub(",",".")))
            if not Options.validLimit(key,n) then
                self.host:notice(message)
                return
            end
            if key=="preview_limit" and n==0 then
                self.host:notice("Use Advanced → Full inventory to remove the article limit.")
                return
            end
            if self.host.transfer then self.host:pauseTransfer() end
            config:set(rule.group,key,n)
            self:rebuild()
        end,"number")
    end

    function Browser:sources(selected)
        local rows={}
        local names=Sources.list(selected)
        local all=true
        for _,loc in ipairs(Sources.library) do all=all and selected[loc]==true end
        rows[#rows+1]=checkbox(all,"All locations","Whole library (excluding Feed)",function()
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
        local function apply()
            if w.host.transfer and (rule.group=="sync" or rule.group=="downloads" or key=="simplify_formatting") then
                w.host:pauseTransfer()
            end
            c.config:set(rule.group,key,not enabled)
            w.compact,w.large=c.config.library.compact,c.config.library.large_text
            w:rebuild()
        end
        rows[#rows+1]=checkbox(enabled,rule[1],rule[2],function()
            if rule[3] and not enabled then w.host:confirm(rule[3],apply) else apply() end
        end)
    end

    function Browser:settings()
        local rows={}
        local function section(title,sub,mode)
            rows[#rows+1]=row(title,sub,function()self:push(mode)end)
        end
        rows[1]=row("Reader access token",self.host:hasToken() and "Set. Tap to change token on save"
            or "Unset. Enter here or use settings/kowise.json",function()
            self:input("Readwise token (saved locally)","",function(s)
                if s:match("%S") then self.host:setToken(s:match("^%s*(.-)%s*$"),self) end
            end,"password")
        end)
        section("Library","Sources, tabs, appearance and swipes","librarySettings")
        section("Downloads","Selection, storage and images","downloadSettings")
        section("Reading","Article font, formatting and finish actions","readingSettings")
        section("Sync","Airplane mode, uploads and position","syncSettings")
        section("Advanced","Full inventory, external access and search","advanced")
        return "Settings",rows
    end
    function Browser:librarySettings()
        local c=self.catalog
        local cap=c.config.library.preview_limit
        local rows={row(Options.limits.preview_limit.title,cap>0 and cap.." for Library and "..cap.." for Feed" or "Full inventory",
            function()self:editLimit("preview_limit")end)}
        if cap>0 then
            rows[#rows+1]=row("Load from",sourceText(c.config.source),function()
                self:push("sources",Sources.selected(c.config.source))
            end)
        end
        local names={}
        for i,tab in ipairs(c.config.library.tabs) do names[i]=tab.name end
        rows[#rows+1]=row("Library tabs",table.concat(names,", "),function()self:push("libraryTabs")end)
        rows[#rows+1]=row("Feed mode",Options.feedModes[c.config.library.feed_mode],
            function()self:push("feedMode")end)
        for _,key in ipairs({"compact","large_text","continue_reading"}) do addFlag(self,rows,key) end
        for _,key in ipairs({"swipe_left","swipe_right"}) do
            rows[#rows+1]=row(key=="swipe_left" and "Swipe left" or "Swipe right",
                Options.swipes[c.config.library[key]],function()self:push("swipes",key)end)
        end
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
            choice("triage","Tap for actions. Download manually"),
            choice("read","Tap to download and open. Sync Feed previews"),
        }
    end
    function Browser:downloadSettings()
        local downloads=self.catalog.config.downloads
        local rows={}
        local function limit(key,hint)
            local rule=Options.limits[key]
            rows[#rows+1]=row(rule.title,hint,function()self:editLimit(key)end)
        end
        for _,key in ipairs({"recent_count","archived_count"}) do
            local n=downloads[key]
            limit(key,n==0 and "All articles" or tostring(n))
        end
        rows[#rows+1]=row("Download selection",scopes[downloads.selection],function()self:push("selection")end)
        local free=self.files.free()
        local available=free and ("%.1f GiB available"):format(free/1073741824) or "Space unavailable"
        local budget=downloads.storage_mb==0 and "∞" or downloads.storage_mb
        limit("storage_mb",("%.1f / %s MiB used. %s"):format(self.files:usage()/1048576,budget,available))
        for _,key in ipairs({"article_mb","images_mb","original_mb"}) do
            limit(key,downloads[key].." MiB. "..Options.limits[key].hint)
        end
        return "Downloads",rows
    end
    local readerFont="Use KOReader font"
    function Browser:readingSettings()
        local rows={}
        local config=self.catalog.config
        local tag=config.reading.finish_tag
        local font=config.reading.font
        rows[1]=row("Article font",font~="" and font or readerFont,function()
            local faces=require("document/credocument"):engineInit().getFontFaces()
            table.sort(faces)
            self:push("articleFonts",faces)
        end)
        addFlag(self,rows,"simplify_formatting")
        addFlag(self,rows,"auto_archive")
        rows[#rows+1]=row("Tag finished articles",tag~="" and "#"..tag or "Off. Tap to set a tag for finished articles",function()
            self:push("tags",{title="Tag finished articles",clear=tag~="",choose=function(name)
                config:set("reading","finish_tag",name)
                self:onBack()
            end})
        end)
        return "Reading",rows
    end
    function Browser:articleFonts(faces)
        local config=self.catalog.config
        local current=config.reading.font
        local function choice(face,title,hint)
            local item=checkbox(current==face,title,hint,function()
                config:set("reading","font",face)
                self.host:applyArticleFont(face)
                self:onBack()
            end)
            if face~="" then item.previewFont=face end
            return item
        end
        local rows={choice("",readerFont,"Follow the font set for each article")}
        local selected
        for _,face in ipairs(faces) do
            if face==current then
                selected=choice(face,face)
            else
                rows[#rows+1]=choice(face,face)
            end
        end
        if selected then
            table.insert(rows,2,selected)
        elseif current~="" then
            rows[1].checked=true
            rows[1].sub=current.." unavailable. Using KOReader font"
        end
        return "Article font",rows
    end
    function Browser:swipes(key)
        local rows={}
        for _,action in ipairs({"page","archive","later","download"}) do
            rows[#rows+1]=checkbox(self.catalog.config.library[key]==action,Options.swipes[action],
                action=="page" and "Default" or "Swipe on an article. Arrows still turn pages",function()
                    self.catalog.config:set("library",key,action)
                    self:onBack()
                end)
        end
        return key=="swipe_left" and "Swipe left" or "Swipe right",rows
    end
    function Browser:syncSettings()
        local rows={}
        addFlag(self,rows,"airplane_mode")
        addFlag(self,rows,"local_changes")
        addFlag(self,rows,"reading_position")
        return "Sync",rows
    end
    function Browser:advanced()
        local c=self.catalog
        local rows={row("Full inventory",c.config.library.preview_limit==0 and "On. Tap to set a limit" or "Off. Full sync can be very large",function()
            if c.config.library.preview_limit==0 then self:editLimit("preview_limit") return end
            self.host:confirm("Load your entire Reader inventory on the next sync? Download settings still apply.",function()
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
