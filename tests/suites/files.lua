local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,widget,display,pdfResponse=helpers.sync,helpers.listed,helpers.widget,helpers.display,helpers.pdfResponse

test("only safe article content becomes readable and archive keeps the original bytes",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("e"),item("b")})
    local missing,why=f:save(item("e",{summary="not the body"}))
    assert(not missing and why)
    eq(c:detail("e").state,"failed")
    local body=[[<p>Some &amp; text</p><pre>code</pre><SCRIPT>x()</SCRIPT><img src="https://example.com/a"><a href="file:///tmp/other">hi</a>]]
    assert(f:save(item("b",{html_content=body})))
    local path=assert(f:readable("b"))
    local h=assert(io.open(path))
    local bytes=h:read("*a")
    h:close()
    assert(bytes:find("Some &amp; text") and bytes:find("<pre>") and not bytes:find("https") and not bytes:find("file:") and not bytes:find("x%(%)"))
    c:edit("b","location","archive")
    eq(f:readable("b"),path)
    eq(c:detail("b").state,"ready")
    c:close()
end)

test("budget counts missing bodies once across locations and never removes anything",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("a"),item("b",{location="later"}),item("c",{location="archive"}),item("d",{location="shortlist"})})
    assert(f:save(item("a",{html_content="<p>Existing</p>"})))
    local function body(q)
        return listed({item(q.id,{html_content="<p>Hello!</p>"})})
    end
    local options={phase="files",files=f,scope="active",limit=1}
    eq(sync(c,body,options).ready,1)
    eq(c:page({ready=true}).count,2)
    eq(sync(c,body,options).ready,1)
    eq(sync(c,body,options).ready,0)
    eq(c:page({ready=true}).count,3)
    f:queue("c")
    eq(sync(c,body,options).ready,1)
    eq(c:page({ready=true}).count,4)
    c:close()
end)

test("raw PDFs require a complete local original and cannot fall back to a login page",function()
    local c=catalog()
    local f=files(c)
    local pdf=item("pdf",{category="pdf",raw_source_url="https://cdn.invalid/signed",html_content="summary"})
    c:ingest({pdf})
    for _,payload in ipairs({"<h1>Login</h1>","%PDF-1.6\nbody\n%%EOF"}) do
        assert(not f:save(pdf,function(q)return pdfResponse(q,payload)end))
        assert(not f:readable("pdf"))
    end
    assert(f:save(pdf,pdfResponse))
    assert(f:readable("pdf"):match("%.pdf$"))
    eq(c:detail("pdf").remote.raw_source_url,nil)
    c:close()
end)

local function pngHeader(w,h)
    local function be(n)return string.char(0,0,math.floor(n/256),n%256)end
    return "\137PNG\r\n\26\n\0\0\0\13IHDR"..be(w)..be(h)
end

test("large inline pictures and covers shrink in workers, preserving the shared budget",function()
    local c=catalog()
    local f=files(c)
    local d=item("large",{image_url="https://media.invalid/cover",
        html_content='<img src="https://media.invalid/chart">Body'})
    c:ingest({d})
    local previous=package.loaded["kowise/resize"]
    local worker,calls=nil,0
    local picture=pngHeader(2560,3111)..string.rep("x",100)
    local function fetch(q)
        if q.url==d.image_url then
            eq(worker,"Saving cover")
            eq(q.cap,6291456-#picture)
            return {code=200,body=pngHeader(1200,630)}
        end
        eq(worker,"Preparing article")
        return {code=200,body=picture}
    end
    package.loaded["kowise/resize"]=function(data,ext,w,h,tw,th)
        calls=calls+1
        eq(ext,"png")
        local side=worker=="Saving cover" and 320 or 1680
        assert(worker and tw<=side and th<=side and math.abs(tw-th*w/h)<2)
        return "smaller jpeg"
    end
    local function process(text,fn)
        worker=text
        local result=fn(fetch)
        worker=nil
        return result
    end
    assert(f:save(d,fetch,process))
    package.loaded["kowise/resize"]=previous
    eq(calls,2)
    local row=c:detail(d.id)
    eq(row.media,0)
    assert(row.cover:match("%.cover%.jpg$"))
    local html=assert(io.open(f:readable(d.id),"rb"))
    assert(html:read("*a"):find("data:image/jpeg;base64,",1,true))
    html:close()
    eq(f:usage(),row.bytes+#"smaller jpeg")
    c:close()
end)

test("unsafe dimensions, failed conversions and oversized output leave the text intact",function()
    local Media=require("kowise/media")
    local previous=package.loaded["kowise/resize"]
    local calls=0
    package.loaded["kowise/resize"]=function()
        calls=calls+1
        if calls==1 then error("codec unavailable") end
        return string.rep("x",200)
    end
    local src=pngHeader(9000,500)
    local m=Media.new(function() return {code=200,body=src} end,500)
    local url="https://media.invalid/image"
    assert(not m:fetch(url,false))
    src=pngHeader(4000,4000)
    assert(not m:fetch(url,false))
    src=pngHeader(16,16)
    eq(m:fetch(url,false),src)
    eq(calls,0)
    src=pngHeader(2500,1400)
    local html,_,omitted=require("kowise/content").article({html_content='<img src="'..url..'" alt="Graph">Body'},
        function(s,n) return m:embed(s,n) end)
    eq(omitted,1)
    assert(html:find("Graph") and html:find("Body"))
    assert(not m:fetch(url,true,100))
    eq(m:fetch(url,true),string.rep("x",200))
    eq(m.budget,500-5*#src-200)
    eq(calls,3)
    package.loaded["kowise/resize"]=previous
end)

test("recovery cleans only recorded Kowise partials and finishes a committed stage after restart",function()
    local c=catalog(os.getenv("KOWISE_TMPDIR").."/recovery.sqlite")
    local f=files(c)
    local d=item("half",{category="pdf",raw_source_url="https://invalid.test/pdf"})
    c:ingest({d,item("safe"),item("full",{category="pdf"})})
    local function interrupted(q)
        local fh=assert(io.open(q.path,"wb"))
        fh:write("%PDF-1.6")
        fh:close()
        return {code=0,reason="Paused"}
    end
    f:save(d,interrupted)
    local partial=c.db:one("SELECT staging FROM files WHERE id='half'").staging
    local other=f.root.."/other.part"
    local fh=assert(io.open(other,"wb"))
    fh:write("unknown")
    fh:close()
    c.db:query("INSERT INTO files(id,state,staging) VALUES('safe','fetching',?)",other)
    local full=item("full",{category="pdf",html_content="failed PDF"})
    assert(not f:save(full))
    local article=item("ready",{html_content="<p>Protected</p>"})
    c:ingest({article})
    f.publish=function()return nil,"Power loss"end
    f:save(article)
    c:close()
    f=files(c)
    f:recover()
    assert(f:readable("ready"))
    eq(io.open(partial),nil)
    assert(io.open(other)):close()
    eq(#f:jobs("active",1,"half"),1)
    assert(not f:save(item("full",{html_content="wrong type"})))
    c:close()
end)

test("coverage lists every missing match, shows partial text and keeps unavailable files out of automatic retries",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("text"),item("absent"),item("web",{location="feed"}),item("failed"),item("archived",{location="archive"})})
    f:pin("web",true)
    f:fail("failed","original unavailable")
    f:save(item("text",{html_content="<img src='http://a'>Body"}))
    assert(c:detail("text").media>0)
    eq(c:page({preset="missing",scope="active"}).count,3)
    eq(c:page({preset="partial",scope="active"}).count,1)
    eq(c:page({preset="failed",scope="active"}).count,1)
    local file=f:readable("text")
    os.remove(file)
    eq(f:verify({}),1)
    eq(c:page({preset="missing",scope="active"}).count,4)
    eq(#f:jobs("active",10),2)
    eq(c:detail("text").state,"missing")
    c:close()
end)

test("transfer failures do not replace a known copy and pausing file verification makes no guesses",function()
    local c=catalog()
    local f=files(c)
    local d=item("stable",{html_content="<p>First</p>"})
    c:ingest({d})
    assert(f:save(d))
    local first=f:readable(d.id)
    c:ingest({item(d.id,{title="Changed remotely"})})
    assert(f:save(item(d.id,{html_content="Changed"})))
    eq(f:readable(d.id),first)
    eq(f:verify({}),0)
    local count,why=f:verify({},function()return nil end)
    eq(count,0)
    eq(why,"Paused")
    c:ingest({item("no-room")})
    f.free=function()return 256*1024*1024 end
    eq(f:save(item("no-room",{html_content="Body"})),nil)
    eq(f:readable(d.id),first)
    eq(c:detail("no-room").state,"failed")
    c:close()
end)

test("retry uses the selected failures and keeps unrelated archives out of Manual",function()
    local c=catalog()
    local f=files(c)
    c.config:set("library","preview_limit",1)
    c:ingest({item("older",{location="archive"})})
    f:fail("older","failed")
    sync(c,function()return listed({item("inside")},"next")end)
    eq(f:counts("active").failed,0)
    eq(f:retry("active"),0)
    eq(f:retry("manual"),0)
    eq(#f:jobs("manual",1),0)
    f:fail("inside","again")
    eq(f:retry("active"),1)
    eq(f:jobs("active",1)[1].id,"inside")
    eq(#f:jobs("manual",1),0)
    f:pin("older",true)
    eq(f:retry("manual"),1)
    eq(f:jobs("manual",1)[1].id,"older")
    c:close()
end)

test("article typography drops publisher sizing, colors, CSS and presentation tags",function()
    local out=assert(require("kowise/content").article({title="Test",html_content=[[
        <head><style>body{color:red}</style></head>
        <H1 style="font-size:64px;color:blue">Headline</H1>
        <small><font face="Georgia" color="pink" size="1">Words</font></small>
        <h6>Section</h6><b>A</b><i>B</i><a href="https://example.com">link</a>
        <span bgcolor="#eee" style="background:red">Last</span>]]}))
    for _,bad in ipairs({"Georgia","64px","red","blue","pink","bgcolor","<small","<h1","<h6",'style="'}) do
        assert(not out:find(bad,1,true),bad)
    end
    for _,good in ipairs({"<strong>Headline</strong>","Words","<strong>Section</strong>","<b>A</b><i>B</i>",
        'href="https://example.com"',"color:inherit","font-size:inherit"}) do assert(out:find(good,1,true),good) end
end)

test("native PDF checks, failed opens and confirmed opens have different outcomes",function()
    local c=catalog()
    local f=files(c)
    local pdf=item("badpdf",{category="pdf",raw_source_url="https://example.invalid/x"})
    c:ingest({pdf})
    f.checks.pdf=function()return false end
    assert(not f:save(pdf,pdfResponse))
    f.checks.pdf=function()return true end
    f.checks.provider=function()return false end
    assert(not f:save(pdf,pdfResponse))
    f.checks.provider=function()return true end
    assert(f:save(pdf,pdfResponse))
    local path=f:readable(pdf.id)
    eq(c:detail(pdf.id).verified,0)
    f:beginOpen(path)
    eq(c:detail(pdf.id).state,"attention")
    eq(f:counts("active").ready,0)
    eq(f:readable(pdf.id),nil)
    eq(f:readable(pdf.id,true),path)
    f:opened(path)
    eq(c:detail(pdf.id).verified,1)
    eq(f:counts("active").ready,1)
    f.checks.pdf=function()return false end
    eq(f:verify({}),1)
    eq(f:counts("active").ready,0)
    c:close()
end)

test("storage previews unopened copies and rechecks pins, sidecars and pending work before local removal",function()
    local c=catalog()
    local f=files(c)
    local sidecar={}
    f.checks.protected=function(path)return sidecar[path] end
    for _,id in ipairs({"delete","pinned","trip","notes","active","changed","sidecar"}) do
        local d=item(id,{html_content="Contents of "..id,tags=id=="trip" and {"trip"} or {}})
        c:ingest({d})
        assert(f:save(d))
    end
    local path=f:readable("delete")
    f:pin("pinned",true)
    c:freeze({tag="trip"})
    c:edit("notes","notes","State")
    c:capture(f:readable("active"),nil,0.2)
    local h=assert(io.open(f:readable("changed"),"wb"))
    h:write("Changed")
    h:close()
    sidecar[f:readable("sidecar")]=true
    for _,id in ipairs({"pinned","trip","notes","active","changed","sidecar"}) do
        assert(not f:removable(id),id)
    end
    local approved=f:removable("delete")
    assert(approved)
    f:pin("delete",true)
    assert(not f:removeCopy(approved))
    f:pin("delete",false)
    local w=widget(c,f)
    display.tap(w,"Actions")
    display.tap(w,"Storage")
    display.tap(w,"Review downloads")
    display.tap(w,"☐ A day delete")
    display.tap(w,"Remove 1 downloads")
    assert(f:readable("delete"))
    display.tap(w,"Confirm removal")
    eq(io.open(path),nil)
    eq(c:detail("delete").state,"removed")
    eq(c:detail("delete").title,"A day delete")
    eq(#f:jobs("active",1,"delete"),0)
    eq(c:status().edits,1)
    eq(f:storage().copies,6)
    display.tap(w,"A day delete","hold")
    display.tap(w,"Restore on device")
    eq(f:jobs("manual",1)[1].id,"delete")
    c:close()
end)

test("Storage edits bounded sizes on a small screen and enforces the original file cap",function()
    local c=catalog()
    local f=files(c)
    display.w,display.h=758,1024
    local w=widget(c,f)
    w:push("storage")
    display.paint(w)
    local bytes=require("kowise/options").bytes
    eq(bytes(c.config.downloads.article_mb),7864320)
    eq(bytes(c.config.downloads.images_mb),6291456)
    eq(bytes(c.config.downloads.original_mb),33554432)
    local answer="7,5"
    function w:input(_,_,fn)fn(answer)end
    display.tap(w,"Max article file size")
    eq(c.config.downloads.article_mb,7.5)
    answer="6.5"
    display.tap(w,"Image budget per article")
    eq(c.config.downloads.images_mb,6.5)
    answer="6.55"
    display.tap(w,"Image budget per article")
    assert(w.host.last:find("decimal"))
    eq(c.config.downloads.images_mb,6.5)
    answer="1"
    display.tap(w,"Max article file size")
    display.tap(w,"Max PDF or EPUB size")
    answer="0"
    display.tap(w,"Image budget per article")
    eq(c.config.downloads.images_mb,0)
    local pdf=item("doc",{category="pdf",source_url="https://example.invalid/test.pdf"})
    local article=item("giant",{html_content=string.rep("x",1024*1024)})
    local plain=item("plain",{html_content='<img src="https://example.invalid/image">Body'})
    c:ingest({pdf,article,plain})
    local ok,reason=f:save(article)
    assert(not ok and reason:find("size limit"))
    eq(f:readable(article.id),nil)
    assert(f:save(plain,function()error("images are disabled")end))
    assert(not f:save(pdf,function(q)
        eq(q.cap,1024*1024)
        return {code=0,reason="Response too large"}
    end))
    eq(f:readable(pdf.id),nil)
    display.w,display.h=1264,1680
    c:close()
end)

test("inline images and cover share a budget, skipped images preserve article text",function()
    local c=catalog()
    local f=files(c)
    c.config:set("downloads","images_mb",3)
    local d=item("photos",{image_url="https://images.invalid/cover",
        html_content=string.rep('<img src="https://images.invalid/x" alt="Alt">',3)..
            '<img src="file:bad">Article body'})
    c:ingest({d})
    local expected={3072,1536,768,640}
    local sizes={1536,768,128}
    local calls=0
    local png=pngHeader(256,256)
    assert(f:save(d,function(q)
        calls=calls+1
        eq(q.op,"image")
        eq(q.url,calls==4 and d.image_url or "https://images.invalid/x")
        eq(q.cap,expected[calls]*1024)
        if calls==4 then
            return {code=200,body=png..string.rep("0",q.cap-#png)}
        end
        if calls==3 then return {code=0,bytes=sizes[calls]*1024} end
        return {code=200,body=png..string.rep("0",sizes[calls]*1024-#png)}
    end))
    eq(calls,4)
    local row=c:detail("photos")
    assert(row.cover)
    eq(row.media,2)
    eq(f:counts("active").partial,1)
    local file=assert(io.open(f:readable("photos")))
    local text=file:read("*a")
    file:close()
    eq(select(2,text:gsub("data:image/png;base64,ZHVtbXk=","")),2)
    assert(text:find("[Alt]",1,true) and text:find("Article body",1,true))
    c:close()
end)

test("encoded images must fit in the final HTML after reserving the full text",function()
    local article=require("kowise/content").article
    local d=item("budget",{html_content='<img src="https://example.invalid/a" alt="diagram">Final paragraph'})
    local fallback=assert(article(d))
    local encoded="data:image/png;base64,ABCD"
    local withImage=assert(article(d,function()return encoded end))
    local exact,_,missing=article(d,function()return encoded end,true,#withImage)
    eq(exact,withImage)
    eq(missing,0)
    local smaller,_,skipped=article(d,function()return encoded end,true,#withImage-1)
    eq(smaller,fallback)
    eq(skipped,1)
    assert(smaller:find("Final paragraph",1,true))
end)

test("removing and restoring a copy releases its cover, preserving modified assets",function()
    local c=catalog()
    local f=files(c)
    local d=item("cover-replace",{html_content="unread",image_url="https://example.test/cover.png"})
    c:ingest({d})
    f.checks.protected=function()return false end
    local png=pngHeader(256,256)
    local function dl()return {code=200,body=png} end
    assert(f:save(d,dl))
    local old=c:detail(d.id).cover
    eq(f:usage(),c:detail(d.id).bytes+#png)
    assert(f:removeCopy(f:removable(d.id)))
    eq(io.open(old,"rb"),nil)
    eq(c:detail(d.id).cover,nil)
    eq(f:usage(),0)
    f:queue(d.id)
    assert(f:save(d,dl))
    local current=c:detail(d.id).cover
    assert(current~=old)
    local h=assert(io.open(current,"wb"))
    h:write("changed")
    h:close()
    assert(f:removeCopy(f:removable(d.id)))
    assert(io.open(current,"rb")):close()
    eq(c:detail(d.id).cover,nil)
    eq(f:usage(),0)
    c:close()
end)
