local updates=...
local WidgetContainer=require("ui/widget/container/widgetcontainer")
local UI=require("ui/uimanager")
local Dispatcher=require("dispatcher")
local Storage=require("datastorage")
local Device=require("device")
local lfs=require("libs/libkoreader-lfs")
local ffiUtil=require("ffi/util")
local Position=require("kowise/position")
local Settings=require("kowise/settings")
local Transfer=require("kowise/transfer")
require("kowise/transport").userAgent="Kowise/"..updates.version

local Kowise=WidgetContainer:extend{name="kowise",is_doc_only=false}
local returning,pendingJump,settings
local markRead="Mark as read"
local returnToList="Return to KOWise"

local function webLink(url)
    if type(url)~="string" or url:find("[%s%c\\]") then return false end
    local authority=url:match("^[Hh][Tt][Tt][Pp][Ss]?://([^/?#]+)")
    return authority~=nil and not authority:find("@",1,true)
end

-- KOReader can retry a failed init in another window. Only the first can confirm.
local firstInit=true
function Kowise:init()
    local confirm=firstInit
    firstInit=false
    self.version=updates.version
    Transfer.attach(self)
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()
    if self.ui.link and self.ui.link.addToExternalLinkDialog then
        self.ui.link:addToExternalLinkDialog("26_kowise",function(link,url)
            return {
                text="Add to Readwise",
                show_in_dialog_func=webLink,
                callback=function()
                    UI:close(link.external_link_dialog)
                    if webLink(url) then self:saveLink(url) end
                end,
            }
        end)
    end
    if not self.ui.document and returning then
        local profile=returning
        returning=nil
        self.ui:registerPostInitCallback(function()
            UI:nextTick(function()
                if require("apps/filemanager/filemanager").instance==self.ui and self:profile()==profile then
                    self:onOpenKowise()
                end
            end)
        end)
    end
    if confirm then updates:ready() end
    if updates.warning then
        self:notice(updates.warning)
        updates.warning=nil
    end
end

function Kowise:onDispatcherRegisterActions()
    Dispatcher:registerAction("kowise_open",{category="none",event="OpenKowise",title="Open Kowise",general=true})
    Dispatcher:registerAction("kowise_sync",{category="none",event="KowiseSync",title="Kowise offline & sync",general=true})
    Dispatcher:registerAction("kowise_details",{category="none",event="KowiseDetails",title="Kowise article details",reader=true})
    Dispatcher:registerAction("kowise_back",{category="none",event="BackToKowise",title=returnToList,reader=true})
    Dispatcher:registerAction("kowise_tags",{category="none",event="KowiseTags",title="Kowise edit tags",reader=true})
    Dispatcher:registerAction("kowise_finish",{category="none",event="KowiseFinish",title="Kowise mark as read",reader=true})
    Dispatcher:registerAction("kowise_next",{category="none",event="KowiseArchiveNext",title="Kowise archive & next",reader=true})
end

-- KOReader caches the parent menu. Read article and transfer state on each tap.
function Kowise:menuItems()
    local items={}
    if self.managed then
        local d=self.catalog:detail(self.managed.id)
        items[#items+1]={text="Edit tags",callback=function()self:onKowiseTags()end}
        if not self:isFinished() then
            items[#items+1]={text=markRead,callback=function()self:onKowiseFinish()end}
        end
        items[#items+1]={text="Article details",callback=function()self:onKowiseDetails()end}
        if d.location~="archive" then
            items[#items+1]={text="Archive & next",callback=function()self:onKowiseArchiveNext()end}
        end
        items[#items].separator=true
        items[#items+1]={text="Browse library (keep article open)",callback=function()self:onOpenKowise()end}
    else
        items={
            {text="Open library",callback=function()self:onOpenKowise()end},
            {text="Offline & sync",callback=function()self:onKowiseSync()end},
            {text="Settings",callback=function()self:show("settings")end},
        }
    end
    if not self.ui.document then
        items[#items+1]={text="Check for updates (v"..updates.version..")",callback=function()
            require("kowise/update")(self,updates)
        end}
    end
    if self.transfer then
        items[#items+1]={text="Pause: "..self.transfer.text,callback=function()self:pauseTransfer()end}
    elseif self.catalog and self.catalog:state("paused_job") then
        items[#items+1]={text="Resume transfer",callback=function()self:resumeTransfer()end}
    end
    return items
end

function Kowise:addToMainMenu(menu)
    if self.managed then
        -- KOReader caches the order across documents and skips absent items.
        local nav=require("ui/elements/reader_menu_order").navi
        if not require("util").arrayContains(nav,"kowise_article") then
            table.insert(nav,1,"kowise_article")
            table.insert(nav,1,"kowise_back")
        end
        menu.kowise_back={text=returnToList,callback=function()self:onBackToKowise()end}
    end
    menu[self.managed and "kowise_article" or "kowise"]={
        text="Kowise",sub_item_table_func=function()return self:menuItems()end,
    }
end

function Kowise:notice(text,timeout)
    UI:show(require("ui/widget/infomessage"):new{text=text,timeout=timeout})
end
function Kowise:confirm(text,callback)
    UI:show(require("ui/widget/confirmbox"):new{
        text=text,ok_text="Continue",ok_callback=function()
            if not pcall(callback) then self:notice("Kowise could not save this change. Check local storage.") end
        end,
    })
end

function Kowise:settings()
    -- FileManager and ReaderUI replace one another within a KOReader session.
    if not settings then
        local starter=self.path and self.path.."/kowise.json"
        settings=Settings.open(Storage:getFullDataDir().."/settings/kowise.json",starter)
    end
    return settings
end
function Kowise:token()
    return self:settings().token
end
function Kowise:hasToken()
    return Settings.validToken(self:token())
end
function Kowise:profile()
    if self:hasToken() then return require("ffi/sha2").sha256(self:token()):sub(1,24) end
    return "local"
end
function Kowise:setToken(value,browser)
    if not Settings.validToken(value) then self:notice("Invalid token format") return end
    if self.transfer then self:notice("Pause the transfer before switching profiles.") return end
    self:confirm("Save this token in plain text in settings/kowise.json? Changing tokens switches libraries and disables uploads. Other settings are shared.",function()
        if browser.closed then return end
        self:settings():setToken(value)
        UI:close(browser)
        self.catalog:close()
        self.catalog,self.files,self.managed=nil,nil,nil
        self.transferResult=nil
        self:show("sync")
    end)
end

local function protectedFile(path,unmarked)
    if ffiUtil.realpath(path)~=path or lfs.attributes(path,"mode")~="file" then return true end
    return not unmarked and require("docsettings"):hasSidecarFile(path)
end
function Kowise:connect()
    if self.catalog then return end
    local root=assert(ffiUtil.realpath(Storage:getFullDataDir()))
    local profile=self:profile()
    local data=root.."/settings/kowise/"..profile
    local books=root.."/kowise-library/"..profile
    local util=require("util")
    assert(util.makePath(data) and util.makePath(books))
    assert(ffiUtil.realpath(data)==data and ffiUtil.realpath(books)==books)
    local c=self.transfer and self.transfer.catalog or require("kowise/catalog").open(
        data.."/catalog.sqlite3",Device:canUseWAL(),self:settings())
    self.files=require("kowise/files").new(c,books,function()
        if lfs.attributes(books,"mode")~="directory" then return end
        local _,free=ffiUtil.df(books)
        return free
    end,{
        pdf=require("kowise/content").probePdf,
        provider=function(path)return require("document/documentregistry"):hasProvider(path)end,
        protected=function(path,unmarked)
            if self.ui.document and self.ui.document.file==path then return true end
            return Transfer.isOpen(path) or protectedFile(path,unmarked)
        end,
    })
    self.catalog=c
end

function Kowise:show(mode,id)
    local settingsError=self:settings().invalid
    if settingsError then
        self:notice(settingsError)
        return true
    end
    local ok=pcall(function()
        self:connect()
        if not self.browser then
            if not self.transfer then self.files:recover() end
            self.browser=require("kowise/browser"):new{host=self,catalog=self.catalog,files=self.files,
                readerTags=mode=="tags" and id or nil}
            UI:show(self.browser)
            if self.browser.readerTags then return end
        end
        if mode then self.browser:push(mode,id) end
    end)
    if not ok then self:notice("Could not open Kowise. Check storage and KOReader compatibility.") end
    return true
end
function Kowise:onOpenKowise() return self:show() end
function Kowise:onKowiseSync() return self:show("sync") end

function Kowise:jump(entry)
    local marks=self.ui.annotation and self.ui.annotation.annotations
    local target=self.managed and self.catalog:target(self.managed.id,self.ui.document.file,entry,marks)
    if not target or not self.ui.bookmark then
        self:notice("This highlight no longer has a matching local position.")
        return
    end
    self.ui.bookmark:gotoBookmark(target.page,target.pos)
    self.positionBaseline=Position.current(self.ui)
end

function Kowise:open(path,browser,entry)
    if self.ui.document and self.ui.document.file==path then
        if browser then UI:close(browser) end
        if entry then self:jump(entry) end
        return
    end
    if not require("document/documentregistry"):hasProvider(path) then
        self.files:beginOpen(path,"No KOReader provider")
        if browser then browser:rebuild() end
        self:notice("No reader available for this file")
        return
    end
    require("apps/filemanager/filemanagerutil").openFile(self.ui,path,function()
        if browser and browser.closed then return end
        self.files:beginOpen(path)
        pendingJump=entry and {path=path,entry=entry,profile=self:profile()} or nil
        if browser then UI:close(browser) end
        self.catalog:close()
    end)
end

function Kowise:updateTransfer(layout)
    if self.browser then self.browser:updateTransfer(layout) end
    if self.readerReady then
        self.readerBar=self.readerBar or require("kowise/screen").readerBar(self)
        if self.readerBar then self.readerBar:refresh() end
    end
end
function Kowise:pauseTransfer()
    if self.transfer then self.transfer:pause() end
end
function Kowise:dismissTransfer()
    self.transferResult=nil
    self:updateTransfer(true)
end

function Kowise:applyArticleFont(face)
    local article=self.articleFont
    if not article then return end
    local font=self.ui.font
    -- A manual change in KOReader takes precedence when returning to its font.
    if font.font_face~=article.override then
        article.override=nil
        article.original=font.font_face
        article.saved=self.ui.doc_settings:readSetting("font_face")
    end
    if face=="" then
        if not article.override then return end
        face=article.original
        article.override=nil
    else
        article.override=face
    end
    if self.readerReady then
        font:onSetFont(face)
        return
    end
    -- Before the first layout, avoid triggering KOReader's position update.
    font.font_face=face
    self.ui.document:setFontFace(face)
end

-- Style cached articles before layout without rewriting files or their checksums.
function Kowise:onReadSettings()
    local doc=self.ui.document
    if not doc or not doc.setStyleSheet or not doc.file then return end
    local root,name=doc.file:match("^(.*)/kowise%-library/[^/]+/(%x+)%.html$")
    if not name or #name~=32 or root~=ffiUtil.realpath(Storage:getFullDataDir()) then return end

    -- Keep KOReader's stylesheet and let the reader's own tweaks take priority.
    local tweaks=self.ui.styletweak:getCssText() or ""
    doc:setStyleSheet(self.ui.typeset.css,"p { text-indent: 0; margin-bottom: 0.6em; }\n"..tweaks)

    self.articleFont={}
    local face=self:settings().reading.font
    if face=="" then return end
    for _,installed in ipairs(doc:engineInit().getFontFaces()) do
        if installed==face then
            self:applyArticleFont(face)
            return
        end
    end
end

function Kowise:onReaderReady()
    self.readerReady,self.wasReader=true,true
    if self.transfer then self:updateTransfer(true) end
    local path=self.ui.document and self.ui.document.file
    local jump=pendingJump
    pendingJump=nil
    if not path or not path:find("/kowise-library/",1,true) then return end
    if self:settings().invalid then return end
    self:connect()
    self.files:opened(path)
    self.managed=self.catalog:managed(path)
    if not self.managed then self.catalog:close() return end
    self.wasFinished=nil
    self.positionBaseline=Position.current(self.ui)
    self:capture()
    local file=self.managed
    local entry=jump and jump.path==path and self:profile()==jump.profile and jump.entry
    if entry or Position.supported(file) and self.catalog.config.sync.reading_position then
        UI:nextTick(function()
            if self.managed~=file or not self.ui.document or self.ui.document.file~=path then return end
            if entry then self:jump(entry) else self:resumePosition() end
        end)
    end
end

function Kowise:resumePosition()
    if not self.ui.document or not Position.supported(self.managed) or not self.catalog.config.sync.reading_position or self:isFinished() then return end
    local d=self.catalog:detail(self.managed.id)
    if not d or d.path~=self.ui.document.file then return end
    if Position.restore(self.ui,d.progress) then
        self.positionBaseline=Position.current(self.ui)
        self:capture()
    end
end

function Kowise:isFinished()
    local summary=self.ui.doc_settings and self.ui.doc_settings:readSetting("summary")
    return summary~=nil and summary.status=="complete"
end
function Kowise:capture()
    if not self.managed or not self.ui.document then return end
    local marks=self.ui.annotation and self.ui.annotation.annotations
    local complete=self:isFinished()
    local newlyRead=complete and self.wasFinished==false
    local progress,baseline=Position.current(self.ui),self.positionBaseline
    if complete then
        -- Keep KOReader's exact page. Only a new completion may upload 100%.
        progress,baseline=1,newlyRead and 0 or 1
    end
    self.catalog:capture(self.ui.document.file,marks,progress,baseline)
    if newlyRead and self.catalog:finish(self.managed.id)==false then
        self:notice("Finish tag skipped. Check Unsynced Changes before adding it.")
    end
    self.wasFinished=complete
end
function Kowise:onAnnotationsModified() self:capture() end
function Kowise:onSaveSettings()
    -- ReaderFont just saved the active face. Keep its per-document choice intact.
    local article=self.articleFont
    if article and article.override and self.ui.font.font_face==article.override then
        self.ui.doc_settings:saveSetting("font_face",article.saved)
    end
    self:capture()
end
function Kowise:onCloseDocument()
    self.readerReady=nil
    self:capture()
    self.managed=nil
    if self.catalog then self.catalog:close() end
end
function Kowise:onSuspend()
    self:pauseTransfer()
    self.requested=nil
    if self.browser and not self.browser.readerTags then self.catalog:saveState("view",self.browser.view) end
    self:capture()
    if self.catalog then self.catalog:close() end
end
function Kowise:onResume()
    local browser=self.browser
    if browser then UI:nextTick(function()browser:invoke(function()browser:rebuild()end)end) end
end
function Kowise:onCloseWidget()
    -- Switching between ReaderUI and FileManager replaces the plugin instance.
    -- Only a real file manager exit should stop the network worker here.
    if not self.ui.document and not self.ui.tearing_down and not self.wasReader then
        self:pauseTransfer()
    end
    Transfer.detach(self)
    self.requested=nil
    if self.catalog then self.catalog:close() end
end
function Kowise:onKowiseDetails()
    if self.managed then return self:show("detail",self.managed.id) end
end
function Kowise:onKowiseTags()
    if not self.managed then return end
    if self:isFinished()~=self.wasFinished then self:capture() end
    return self:show("tags",self.managed.id)
end
function Kowise:onBackToKowise()
    if not self.managed then return end
    local file=self.managed
    UI:nextTick(function()
        if self.managed~=file then return end
        returning=self:profile()
        self.ui:onHome()
    end)
    return true
end
function Kowise:markAsRead()
    if not self.managed then return end
    self.wasFinished=self:isFinished()
    if self.wasFinished then return end
    self.ui.status:markBook(true)
    self.ui:saveSettings()
    return true
end
function Kowise:onKowiseFinish()
    if not self:markAsRead() then return end
    self:notice("Marked as read",1)
    return true
end

-- ReaderStatus handles EndOfBook first, including its automatic finish option.
function Kowise:onEndOfBook()
    if not self.managed then return end
    if self:isFinished()~=self.wasFinished then self:capture() end
    local dialog
    for w in UI:topdown_widgets_iter() do
        if w==self.ui then break end
        if w.name=="end_document" then dialog=w break end
    end
    if not dialog or not dialog.reinit or dialog.kowise then return end
    dialog.kowise=true
    local row={{text=returnToList,callback=function()
        UI:close(dialog)
        self:onBackToKowise()
    end}}
    local first=dialog.buttons[1]
    local tags={text="Edit tags",callback=function()self:onKowiseTags()end}
    if not self.wasFinished then
        -- Avoid a duplicate native "Mark as finished". Restore its "Mark as
        -- reading" action after marking, keeping Return available in place.
        local toggle
        if first and first[1] and first[1].text_func and first[1].text_func()==require("gettext")("Mark as finished") then
            toggle=table.remove(first,1)
            table.insert(first,1,tags)
            tags=nil
        end
        table.insert(row,1,{text=markRead,callback=function()
            self:markAsRead()
            if toggle then row[1]=toggle else table.remove(row,1) end
            dialog:reinit()
            UI:setDirty(dialog,"ui")
        end})
    end
    if tags then row[#row+1]=tags end
    table.insert(dialog.buttons,1,row)
    dialog:reinit()
end
function Kowise:onKowiseArchiveNext()
    if not self.managed then return end
    local c,id=self.catalog,self.managed.id
    local doc=c:detail(id)
    if doc.location=="archive" then
        self:notice("This item cannot be archived here.")
        return true
    end
    local view=c:state("view") or {location="new"}
    local nextDoc=c:nextReady(view,id,function(candidate) return self.files:readable(candidate) end)
    local nextPath=nextDoc and nextDoc.path
    if not c:edit(id,"location","archive",doc) then
        self:notice("A move is being sent or needs review. In the library, hold Sync and open Unsynced Changes.")
        return true
    end
    view.anchor=nextPath and nextDoc.id or nil
    c:saveState("view",view)
    if not nextPath then return self:onBackToKowise() end
    self:open(nextPath)
    return true
end

function Kowise:saveLink(url)
    if not self:hasToken() then return self:show("settings") end
    if not pcall(self.connect,self) then
        self:notice("Could not open Kowise. Check local storage.")
        return
    end
    Transfer.saveLink(self,url)
end

Kowise.start=Transfer.startOperation

function Kowise:resumeTransfer()
    self:connect()
    self:start(self.browser,"resume")
end

return Kowise
