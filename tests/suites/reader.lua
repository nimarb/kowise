local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local widget,display,actions,fileManager=helpers.widget,helpers.display,helpers.actions,helpers.fm

test("article spacing applies only to KOWise HTML and preserves reader tweaks",function()
    local c=catalog()
    local host=helpers.machine(c)
    local root=require("datastorage"):getFullDataDir()
    local stem=root.."/kowise-library/local/"..string.rep("a",32)
    local doc={}
    function doc:setStyleSheet(base,css) self.base,self.css=base,css end
    host.ui.document=doc
    host.ui.typeset={css="epub.css"}
    host.ui.styletweak={getCssText=function()return "p { color: black; }" end}
    for _,path in ipairs({root.."/other.html",stem..".epub",stem..".pdf","/other"..stem..".html"}) do
        doc.file=path
        host:onReadSettings()
        eq(doc.css,nil)
        eq(host.articleFont,nil)
    end
    doc.file=stem..".html"
    host:onReadSettings()
    eq(doc.base,"epub.css")
    eq(doc.css,"p { text-indent: 0; margin-bottom: 0.6em; }\np { color: black; }")
    c:close()
end)

test("article font picker persists, updates an open article and restores its own font",function()
    local c=catalog()
    local host=helpers.machine(c)
    function host:settings()return c.config end
    local root=require("datastorage"):getFullDataDir()
    local doc={file=root.."/kowise-library/local/"..string.rep("a",32)..".html"}
    local cre={}
    function cre.getFontFaces()return {"Noto Serif","Noto Sans","FreeSans"} end
    function cre.getFontFaceFilenameAndFaceIndex(name,_,italic)
        if name=="Noto Sans" then return "fonts/noto.ttc",2 end
        if name=="Noto Serif" and italic then return "fonts/italic.ttf",0 end
    end
    function doc:engineInit()return cre end
    function doc:setStyleSheet()end
    function doc:setFontFace(face)self.face=face end
    local ui=host.ui
    ui.document=doc
    ui.typeset={css="epub.css"}
    ui.styletweak={getCssText=function()end}
    ui.font={font_face="Noto Serif",onSetFont=function(self,face)self.font_face=face end}
    ui.doc_settings={readSetting=function()return "Noto Serif" end,
        saveSetting=function(self,key,value)self[key]=value end}
    local w=host.browser
    package.loaded["document/credocument"]=doc
    w:push("readingSettings")
    display.paint(w)
    display.tap(w,"Article font")
    assert(display.checked("Use KOReader font"))
    eq(display.find("Use KOReader font").font,"cfont")
    eq(display.find("FreeSans").font,"cfont")
    eq(display.find("Noto Sans").font,"fonts/noto.ttc")
    eq(display.find("Noto Sans").faceIndex,2)
    eq(display.find("Noto Sans").bold,false)
    eq(display.find("Noto Serif").font,"fonts/italic.ttf")
    eq(w.model.rows[2].title,"FreeSans")
    display.tapCheckbox(w,"Noto Sans",false)
    eq(w.mode,"readingSettings")
    eq(c.config.reading.font,"Noto Sans")
    eq(ui.font.font_face,"Noto Serif")
    host:onReadSettings()
    eq(doc.face,"Noto Sans")
    eq(ui.font.font_face,"Noto Sans")
    host:onSaveSettings()
    eq(ui.doc_settings.font_face,"Noto Serif")
    host.readerReady=true
    display.tap(w,"Article font")
    eq(w.model.rows[2].title,"Noto Sans")
    assert(display.checked("Noto Sans"))
    eq(display.find("Noto Sans").font,"fonts/noto.ttc")
    display.tapCheckbox(w,"Use KOReader font",false)
    eq(c.config.reading.font,"")
    eq(ui.font.font_face,"Noto Serif")
    c.config:set("reading","font","Missing font")
    doc.face=nil
    host.readerReady=nil
    host:onReadSettings()
    eq(doc.face,nil)
    display.tap(w,"Article font")
    assert(display.checked("Use KOReader font"))
    assert(w.model.rows[1].sub:find("Missing font unavailable",1,true))
    package.loaded["document/credocument"]=nil
    c:close()
end)

test("plugin installs menu and actions, opens KOReader, captures marks and returns once to a saved list",function()
    local host=dofile("kowise.koplugin/main.lua")
    local function boot(path)
        local ui={menu={registerToMainMenu=function(self,w) self.widget=w end},
            registerPostInitCallback=function(self,fn)self.post=fn end,
            onHome=function(self) self.home=true end}
        if path then ui.document={file=path} else fileManager.instance=ui end
        local w=host:new{ui=ui}
        eq(ui.menu.widget,w)
        if ui.post then ui.post() end
        return w
    end
    local filebrowser=boot()
    local menu={}
    filebrowser:addToMainMenu(menu)
    assert(menu.kowise)
    eq(actions.kowise_open.event,"OpenKowise")
    filebrowser:onOpenKowise()
    local browser=assert(filebrowser.browser)
    local doc=item("live",{html_content="<p>Read me</p>",location="later"})
    browser.catalog:ingest({doc})
    assert(browser.files:save(doc))
    display.paint(browser)
    display.tap(browser,"Later")
    display.tap(browser,"A day live")
    assert(browser.closed)
    local path=assert(filebrowser.ui.file)
    local reader=boot(path)
    reader.ui.annotation={annotations={{drawer="lighten",pos0="a",pos1="b",text="Read me"}}}
    reader.ui.view={footer={percent_finished=0.46}}
    reader:onReaderReady()
    reader:onSaveSettings()
    reader:onBackToKowise()
    assert(reader.ui.home)
    reader:onCloseDocument()
    local returned=boot()
    local b=assert(returned.browser)
    eq(b.view.location,"later")
    eq(b.catalog:detail("live").fraction,0.46)
    eq(b.catalog:entries("live",1,5)[1].passage,"Read me")
    eq(boot().browser,nil)
    b.catalog:close()
end)

test("end dialog edits tags outside the preview, marks read in place and returns separately",function()
    local c=catalog()
    local h=helpers.machine(c)
    local d=item("old-copy",{location="archive",tags={"z-last"},html_content="Body"})
    c:ingest({d,item("current",{tags={"alpha"}})})
    assert(h.files:save(d))
    c.config:set("library","preview_limit",1)
    c.config:set("sync","airplane_mode",true)
    c:saveState("view",{location="later",anchor="old-copy",tag="filtered"})
    local summary={status="reading"}
    h.ui.document={file=h.files:readable(d.id)}
    h.ui.doc_settings={readSetting=function()return summary end}
    h.ui.status={markBook=function(_,complete)assert(complete) summary.status="complete" end}
    h.ui.saveSettings=function()h:onSaveSettings()end
    h.ui.onHome=function()h:capture() h.home=true end
    h.browser=nil
    local ui=require("ui/uimanager")
    local status={text_func=function()return summary.status=="complete" and "Mark as reading" or "Mark as finished" end}
    local dialog={name="end_document",buttons={{status,{text="Book status"}},{{text="File browser"}}},reinit=function()end}
    local iter=ui.topdown_widgets_iter
    function ui:topdown_widgets_iter()
        local stack={h.ui,dialog,{toast=true}}
        return function()return table.remove(stack)end
    end
    h:onEndOfBook()
    eq(#dialog.buttons,2)
    h.managed=assert(c:managed(h.ui.document.file))
    h:capture()
    h:onEndOfBook()
    h:onEndOfBook()
    ui.topdown_widgets_iter=iter
    eq(#dialog.buttons,3)
    eq(dialog.buttons[3][1].text,"File browser")
    eq(dialog.buttons[1][1].text,"Mark as read")
    eq(dialog.buttons[1][2].text,"Return to KOWise")
    eq(dialog.buttons[2][1].text,"Edit tags")
    eq(dialog.buttons[2][2].text,"Book status")
    dialog.buttons[2][1].callback()
    local w=assert(h.browser)
    display.paint(w)
    local title=display.find("Edit tags")
    assert(math.abs(title.x+title.w/2-display.w/2)<=1)
    local searchX,newX=display.find("Search tags").x,display.find("New tag").x
    eq(w.model.rows[1].title,"#z-last")
    eq(w.model.rows[1].checked,true)
    eq(w.model.rows[1].sub,nil)
    display.tapCheckbox(w,"#z-last",true)
    display.tap(w,"Search tags")
    eq(display.find("Search tags").x,searchX)
    eq(display.find("New tag").x,newX)
    display.type(w,"  #LPH ")
    display.tapCheckbox(w,"#alpha",false)
    eq(w.tagQuery,"LPH")
    display.tap(w,"Clear")
    function w:input(_,_,fn)fn("manual")end
    display.tap(w,"New tag")
    display.tap(w,"Done")
    assert(not h.browser and not h.home)
    eq(c:state("view").anchor,"old-copy")
    eq(table.concat(c:detail(d.id).tags,","),"alpha,manual")
    c.config:set("reading","finish_tag","finished")
    dialog.buttons[1][1].callback()
    assert(not h.home)
    eq(dialog.buttons[1][1].text_func(),"Mark as reading")
    eq(c:detail(d.id).fraction,1)
    dialog.buttons[1][2].callback()
    assert(h.home)
    eq(table.concat(c:detail(d.id).tags,","),"alpha,finished,manual")
    eq(c:status().waiting,1)
    assert(c:undo())
    eq(table.concat(c:detail(d.id).tags,","),"alpha,manual")
    c:close()
end)

test("reader menu updates per article, marking read keeps the page and queues progress once",function()
    local c=catalog()
    local h=helpers.machine(c)
    local d=item("halfway",{html_content="Body",tags={"travel"}})
    c:ingest({d})
    assert(h.files:save(d))
    c.config:set("sync","reading_position",true)
    c.config:set("reading","auto_archive",true)
    local summary={status="reading"}
    h.ui.document={file=h.files:readable(d.id)}
    h.ui.doc_settings={readSetting=function()return summary end}
    h.ui.status={markBook=function(_,complete)assert(complete) summary.status="complete" end}
    h.ui.saveSettings=function()h:onSaveSettings()end
    h.ui.view={footer={percent_finished=0.42}}
    h.managed=c:managed(h.ui.document.file)
    h.positionBaseline=0.42
    h:capture()
    local function menu()
        local labels={}
        for _,entry in ipairs(h:menuItems()) do labels[entry.text]=entry.callback end
        return labels
    end
    local before=menu()
    assert(before["Edit tags"] and before["Archive & next"] and not before["Return to KOWise"])
    assert(not before["Settings"] and not before["Offline & sync"] and not before["Resume transfer"])
    before["Mark as read"]()
    eq(summary.status,"complete")
    eq(h.ui.view.footer.percent_finished,0.42)
    eq(c:detail(d.id).fraction,1)
    eq(c:resume(),nil)
    eq(c:detail(d.id).location,"archive")
    h:onSaveSettings()
    eq(c:status().edits,2)
    local sent=helpers.sync(c,function(q)
        if q.op=="patch" then
            eq(q.body.reading_progress,1)
            eq(q.body.location,nil)
            d.reading_progress=1
            return {code=200}
        end
        eq(q.op,"get")
        return helpers.listed({d})
    end,{phase="changes",progress=true})
    eq(sent.sent,1)
    h:onSaveSettings()
    eq(c:status().edits,1)
    eq(helpers.firstChange(c).field,"location")
    local after=menu()
    assert(after["Browse library (keep article open)"])
    assert(not after["Mark as read"] and not after["Archive & next"])
    c:saveState("paused_job",{kind="download"})
    assert(menu()["Resume transfer"])
    h.transfer={text="Downloading"}
    assert(menu()["Pause: Downloading"] and not menu()["Resume transfer"])
    c:close()
end)

test("offline mode blocks sync and switching profiles preserves each library across restart",function()
    local calls,tokens={},{}
    local network=package.loaded["ui/network/manager"]
    local factory=dofile("kowise.koplugin/main.lua")
    local function boot(module)
        local w=module:new{ui={menu={registerToMainMenu=function()end}}}
        function w:notice(s) self.last=s end
        function w:confirm(_,fn) fn() end
        w:onOpenKowise()
        return w
    end
    package.loaded["ui/network/manager"]={runWhenConnected=function(_,fn)
        calls[#calls+1]="network"
        fn()
    end}
    helpers.transport.fetch=function(q,token)
        calls[#calls+1]=q.op
        tokens[#tokens+1]=token
        if q.op=="tags" then return {code=200,body='{"results":[{"key":"web","name":"Web"}],"nextPageCursor":null}'} end
        local doc=item("retrieved",{html_content="<p>Body</p>"})
        return {code=200,body=require("dkjson").encode({results={doc}})}
    end
    local h=boot(factory)
    assert(not h:hasToken())
    h.catalog:ingest({item("local-only")})
    h:setToken("dummy-1",h.browser)
    eq(#calls,0)
    local c=h.catalog
    eq(c:detail("local-only"),nil)
    c.config:set("sync","airplane_mode",true)
    h:start(h.browser,"sync")
    eq(#calls,0)
    c.config:set("sync","airplane_mode",false)
    eq(h.browser.mode,"sync")
    h:start(h.browser,"sync")
    eq(h.browser.mode,"library")
    eq(table.concat(calls,","),"network,list,list,body,tags")
    eq(c:tagSuggestions(nil,"web",1,5)[1].name,"Web")
    eq(tokens[1],"dummy-1")
    eq(c:detail("retrieved").state,"ready")
    c.config:set("sync","local_changes",false)
    c:edit("retrieved","location","archive")
    h:start(h.browser,"sync")
    eq(table.concat(calls,","),"network,list,list,body,tags,network,list,list")
    eq(c:status().edits,1)
    h:setToken("dummy-2",h.browser)
    eq(h.catalog:status().edits,0)
    eq(h.catalog:detail("retrieved"),nil)
    eq(#h.catalog:tagSuggestions(nil,"web",1,5),0)
    -- Reopen before any settings edit could incidentally persist the new token.
    local fingerprint=h:profile()
    h.catalog:ingest({item("session")})
    h.catalog:close()
    local reader=boot(factory)
    eq(reader:profile(),fingerprint)
    assert(reader:hasToken())
    reader.catalog:close()
    local restart=boot(dofile("kowise.koplugin/main.lua"))
    eq(restart:token(),"dummy-2")
    eq(restart:profile(),fingerprint)
    eq(restart.catalog:detail("session").id,"session")
    restart:setToken("dummy-1",restart.browser)
    eq(restart.catalog:detail("retrieved").location,"archive")
    restart.catalog:close()
    package.loaded["ui/network/manager"]=network
end)

test("Advanced enables local indexing and Search in uses it",function()
    local h=dofile("kowise.koplugin/main.lua"):new{ui={menu={registerToMainMenu=function()end}}}
    function h:notice(text)self.last=text end
    function h:confirm(_,fn)fn()end
    h:onOpenKowise()
    local c=h.catalog
    if not c:hasFTS() then c:close() return end
    local book=item("index-test",{html_content="<p>Possibilities</p>"})
    c:ingest({book})
    h.files:save(book)
    local w=h.browser
    function w:input(_,_,fn)fn("Possibilities")end
    w:push("advanced")
    display.paint(w)
    display.tap(w,"Index article text")
    eq(c.config.library.index_article_text,true)
    w:push("filter")
    display.paint(w)
    display.tap(w,"Search in")
    display.tap(w,"Article text")
    eq(w.model.rows[1].title,"A day index-test")
    eq(w.view.within,"text")
    c:close()
end)

test("reader-side article actions belong only to managed books, unrelated readers stay idle",function()
    local module=dofile("kowise.koplugin/main.lua")
    local h=module:new{ui={menu={registerToMainMenu=function()end},document={file="/books/other.epub"}}}
    h:onReaderReady()
    eq(h.catalog,nil)
    h:onKowiseDetails()
    eq(h.browser,nil)
    h:connect()
    local d=item("reader-actions",{html_content="A sentence."})
    h.catalog:ingest({d})
    h.files:save(d)
    h.ui.document.file=h.files:readable(d.id)
    h:onReaderReady()
    h:onKowiseDetails()
    eq(h.browser.selected,d.id)
    eq(h.browser.mode,"detail")
    h:onSuspend()
    eq(h.catalog.db.conn,nil)
    h:onResume()
    eq(h.browser.selected,d.id)
    h.catalog:close()
end)

test("Add to Readwise saves only the tapped web link, including from unrelated books",function()
    local buttons={["25_wallabag"]=true}
    local link={addToExternalLinkDialog=function(_,key,fn)buttons[key]=fn end}
    local h=dofile("kowise.koplugin/main.lua"):new{ui={link=link,document={file="/books/other.epub"},
        menu={registerToMainMenu=function()end}}}
    function h:notice(text)self.last=text end
    h:onReaderReady()
    local button=assert(buttons["26_kowise"])
    assert(buttons["25_wallabag"])
    local url="https://example.org/article?a=1&b=2#notes"
    local add=button(link,url)
    eq(add.text,"Add to Readwise")
    assert(add.show_in_dialog_func(url))
    assert(add.show_in_dialog_func("http://example.org"))
    for _,other in ipairs({"file:///private","mailto:name@example.org","#note","https://","https://user:pass@example.org/"}) do
        assert(not add.show_in_dialog_func(other))
    end
    eq(h.catalog,nil)
    local closed=0
    link.external_link_dialog={onCloseWidget=function()closed=closed+1 end}
    local requests={}
    local reply={code=201,body='{"id":"new-article"}'}
    helpers.transport.fetch=function(q,token)
        requests[#requests+1]=helpers.transport.prepare(q,token)
        return reply
    end
    h:settings():setToken("link-test")
    h:settings():set("sync","airplane_mode",true)
    add.callback()
    eq(closed,1)
    assert(h.last:find("Airplane mode"))
    eq(#requests,0)
    h:settings():set("sync","airplane_mode",false)
    h:connect()
    h.catalog:saveState("paused_job",{kind="download"})
    h.catalog:saveState("last_transfer",{kind="download",message="Storage budget reached"})
    add.callback()
    eq(#requests,1)
    local r=requests[1]
    eq(r.method,"POST")
    eq(r.url,"https://readwise.io/api/v3/save/")
    eq(r.headers.Authorization,"Token link-test")
    eq(r.body,require("dkjson").encode({url=url}))
    eq(h.last,"Added to Readwise")
    eq(#h.catalog:state("write_times"),1)
    eq(h.catalog:state("paused_job").kind,"download")
    local _,rows=widget(h.catalog,h.files,h):sync()
    local hints={}
    for _,row in ipairs(rows) do hints[row.title]=row.sub end
    eq(hints["Sync diagnostics"],"Storage budget reached")
    reply={code=200,body='{"id":"new-article"}'}
    add.callback()
    eq(h.last,"Already in Readwise")
    reply={code=401,reason="Check access token"}
    add.callback()
    assert(h.last:find("Check access token") and not h.transferResult.complete)
    reply={code=201,body='{}'}
    add.callback()
    assert(not h.transferResult.complete)
    eq(#requests,4)
    h.catalog:close()
end)

test("KOReader plugin loader wraps the packaged module and dispatches OpenKowise through the real event path",function()
    package.loaded["ui/widget/buttondialog"]={}
    package.loaded["ui/widget/confirmbox"]={}
    package.loaded["ui/widget/infomessage"]={}
    package.loaded.logger={dbg=function()end,warn=function(...)error(table.concat({...}," "))end,
        err=function(...)error(table.concat({...}," "))end}
    local loader=require("pluginloader")
    function loader:_discover()
        return {{main="kowise.koplugin/main.lua",meta="kowise.koplugin/_meta.lua",
            path="kowise.koplugin",name="kowise"}}
    end
    local plugins=loader:loadPlugins()
    eq(plugins[1].fullname,"Kowise")
    eq(plugins[1].is_doc_only,false)
    local ok,host=loader:createPluginInstance(plugins[1],{ui={menu={registerToMainMenu=function()end}}})
    assert(ok)
    local Event=require("ui/event")
    assert(host:handleEvent(Event:new("OpenKowise")))
    assert(host.browser)
    assert(host:handleEvent(Event:new("KowiseSync")))
    eq(host.browser.mode,"sync")
    host:handleEvent(Event:new("CloseWidget"))
    eq(host.catalog.db.conn,nil)
    loader:finalize()
    assert(not loader:isPluginLoaded("kowise"))
end)

test("Continue reading, notebook jumps and auto-archive use native KOReader state",function()
    local module=dofile("kowise.koplugin/main.lua")
    local function boot()
        local h=module:new{ui={menu={registerToMainMenu=function()end}}}
        function h:notice(t)self.last=t end
        function h:confirm(_,fn)fn()end
        h:connect()
        return h
    end
    local fm=boot()
    local c=fm.catalog
    local d=item("goto",{html_content="A sentence."})
    c:ingest({d})
    assert(fm.files:save(d))
    local path=assert(fm.files:readable(d.id))
    local mark={drawer="lighten",pos0="x1",pos1="x2",page="where",text="A sentence."}
    c:capture(path,{mark},0.42)
    local w=widget(c,fm.files,fm)
    display.tap(w,"Continue reading (42%): A day goto")
    eq(fm.ui.file,path)
    local reader=boot()
    local status={status="reading"}
    local function setup(r)
        r.ui.document={file=path}
        r.ui.doc_settings={readSetting=function()return status end}
        r.ui.annotation={annotations={mark}}
        r.ui.view={footer={percent_finished=0.42}}
        r.ui.bookmark={gotoBookmark=function(_,page,pos) r.target=page.."/"..pos end}
        r:onReaderReady()
    end
    setup(reader)
    eq(reader.catalog:detail("goto").verified,1)
    reader:onKowiseDetails()
    w=reader.browser
    display.paint(w)
    display.tap(w,"Notebook")
    display.tap(w,"A sentence.")
    display.tap(w,"Go to highlight")
    eq(reader.target,"where/x1")
    local entry=reader.catalog:entries("goto",1,5)[1]
    reader.target=nil
    mark.text="Other"
    reader:jump(entry)
    eq(reader.target,nil)
    mark.text="A sentence."
    status.status="complete"
    reader:onSaveSettings()
    eq(reader.catalog:detail("goto").location,"new")
    reader.catalog.config:set("reading","auto_archive",true)
    reader.catalog.config:set("reading","finish_tag","kindle")
    eq(c.config.reading.auto_archive,true)
    reader:onSaveSettings()
    eq(reader.catalog:detail("goto").location,"new")
    status.status="reading"
    reader.ui.view.footer.percent_finished=1
    reader:onSaveSettings()
    eq(reader.catalog:detail("goto").location,"new")
    eq(#reader.catalog:detail("goto").tags,0)
    status.status="complete"
    reader:onCloseDocument()
    eq(c:detail("goto").location,"archive")
    eq(c:detail("goto").tags[1],"kindle")
    assert(c:undo())
    eq(c:detail("goto").location,"new")
    eq(#c:detail("goto").tags,0)
    fm.ui.file=nil
    local fromList=widget(c,fm.files,fm)
    fromList:push("notebook","goto")
    display.paint(fromList)
    display.tap(fromList,"A sentence.")
    display.tap(fromList,"Go to highlight")
    eq(fm.ui.file,path)
    local reopened=boot()
    setup(reopened)
    eq(reopened.target,"where/x1")
    reopened:onCloseDocument()
    eq(c:detail("goto").location,"new")
    eq(#c:detail("goto").tags,0)
    c.config:set("reading","finish_tag","")
    c.config:set("reading","auto_archive",false)
    c:close()
end)

test("Archive & next follows the saved view across missing copies and never wraps",function()
    local c=catalog()
    local f=files(c)
    local docs={}
    for i=1,47 do
        docs[i]=item(("lost%02d"):format(i),{html_content="Body"})
    end
    c:ingest(docs)
    for i,d in ipairs(docs) do
        assert(f:save(d))
        if i>1 and i<47 then assert(os.remove(f:readable(d.id))) end
    end
    local view={location="new",sort="title",size=2,anchor="lost01",ready=true}
    local function available(id)return f:readable(id)end
    eq(c:nextReady(view,"lost01",available).id,"lost47")
    eq(f:counts("active").ready,2)

    local later=item("lost03b",{location="later",html_content="Later"})
    c:ingest({item("lost02a"),later})
    assert(f:save(later))
    view.ready=nil
    eq(c:nextReady(view,"lost01",available).id,"lost47")
    eq(c:nextReady(view,"lost47",available),nil)
    eq(view.anchor,"lost01")
    c:close()
end)

test("Archive and next keeps the active article when a move is sending or in review",function()
    local c=catalog()
    local h=dofile("kowise.koplugin/main.lua"):new{catalog=c,files=files(c),ui={menu={registerToMainMenu=function()end}}}
    function h:notice(text)self.last=text end
    local d=item("active-conflict",{html_content="Hello"})
    c:ingest({d})
    assert(h.files:save(d))
    h.managed=c:managed(h.files:readable(d.id))
    c:edit(d.id,"location","later")
    local op=helpers.firstChange(c)
    for _,state in ipairs({"sending","review"}) do
        c:setChange(op,state)
        assert(h:handleEvent(require("ui/event"):new("KowiseArchiveNext")))
        eq(c:detail(d.id).location,"later")
        assert(h.last:find("review"))
    end
    c:close()
end)
