local helpers=...
local test,eq,item,catalog,files=helpers.test,helpers.eq,helpers.item,helpers.catalog,helpers.files
local sync,listed,pdfResponse=helpers.sync,helpers.listed,helpers.pdfResponse
local read,write=helpers.read,helpers.write

test("only safe article content becomes readable and archive keeps the original bytes",function()
    local c=catalog()
    local f=files(c)
    c:ingest({item("e")})
    local missing,why=f:save(item("e",{summary="not the body"}))
    assert(not missing and why)
    eq(c:detail("e").state,"failed")
    c.config:set("downloads","external",false)
    local body=[[<head><style>body{color:red}</style></head>
        <h2 style="font-size:900px;color:red">Heading</h2>
        <p>Some &amp; text</p><pre>code</pre><b>A</b><i>B</i><SCRIPT>x()</SCRIPT>
        <small><font face="Georgia" color="pink">Words</font></small>
        <a href="https://example.com">link</a>
        <img src="https://example.com/a"><a href="file:///tmp/other">hi</a>]]
    local function save(id,simplify,heading)
        c.config:set("reading","simplify_formatting",simplify)
        local article=item(id,{html_content=body,image_url="https://example.com/cover"})
        c:ingest({article})
        assert(f:save(article,function()error("unexpected external request")end))
        local path=assert(f:readable(id))
        local bytes=read(path)
        for _,term in ipairs({heading,"Some &amp; text","<pre>","<b>A</b><i>B</i>","Words",'href="https://example.com"'}) do
            assert(bytes:find(term,1,true),term)
        end
        for _,term in ipairs({"example.com/a","file:","x()","color:red","900px","Georgia","pink",'style="'}) do
            assert(not bytes:find(term,1,true),term)
        end
        return path
    end
    save("simple",true,"<strong>Heading</strong>")
    local path=save("b",false,"<h2>Heading</h2>")
    local bytes=read(path)
    c:edit("b","location","archive")
    c:ingest({item("b",{title="Changed remotely"})})
    assert(f:save(item("b",{html_content="Changed"})))
    eq(f:readable("b"),path)
    eq(read(path),bytes)
    eq(c:detail("b").state,"ready")
    c:close()
end)

test("raw PDFs require a complete local original and cannot fall back to a login page",function()
    local c=catalog()
    local f=files(c)
    local pdf=item("pdf",{category="pdf",raw_source_url="https://cdn.invalid/signed",html_content="summary"})
    c:ingest({pdf})
    local ok,_,stop=f:save(pdf,function()return {code=503,reason="HTTP 503"}end)
    assert(not ok and not stop)
    eq(c:detail(pdf.id).state,"failed")
    for _,payload in ipairs({"<h1>Login</h1>","%PDF-1.6\nbody\n%%EOF"}) do
        assert(not f:save(pdf,function(q)return pdfResponse(q,payload)end))
        assert(not f:readable("pdf"))
    end
    f.checks.pdf=function()return false end
    assert(not f:save(pdf,pdfResponse))
    f.checks.pdf=function()return true end
    f.checks.provider=function()return false end
    assert(not f:save(pdf,pdfResponse))
    f.checks.provider=function()return true end
    assert(f:save(pdf,pdfResponse))
    assert(f:readable("pdf"):match("%.pdf$"))
    eq(c:detail("pdf").remote.raw_source_url,nil)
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

local function pngHeader(w,h)
    local function be(n)return string.char(0,0,math.floor(n/256),n%256)end
    return "\137PNG\r\n\26\n\0\0\0\13IHDR"..be(w)..be(h)
end

test("large inline pictures and covers shrink in workers",function()
    local c=catalog()
    local f=files(c)
    local d=item("large",{image_url="https://media.invalid/cover",
        html_content='<img src="https://media.invalid/chart">Body'})
    c:ingest({d})
    local previous=package.loaded["kowise/resize"]
    local workers,calls=0,0
    local picture=pngHeader(2560,3111)..string.rep("x",100)
    local cover=pngHeader(1200,630)
    local function fetch(q)
        if q.url==d.image_url then
            eq(q.cap,6291456)
            return {code=200,body=cover}
        end
        return {code=200,body=picture}
    end
    package.loaded["kowise/resize"]=function(data,ext,w,h,tw,th)
        calls=calls+1
        eq(ext,"png")
        local side=data==cover and 320 or 1680
        assert(tw<=side and th<=side and math.abs(tw-th*w/h)<2)
        return "smaller jpeg"
    end
    local function process(_,fn)
        workers=workers+1
        return fn(fetch)
    end
    assert(f:save(d,function()error("image requested outside worker")end,process))
    package.loaded["kowise/resize"]=previous
    eq(workers,2)
    eq(calls,2)
    local row=c:detail(d.id)
    eq(row.media,0)
    assert(row.cover:match("%.cover%.jpg$"))
    assert(read(f:readable(d.id)):find("data:image/jpeg;base64,",1,true))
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
    local c=helpers.disk()
    local f=files(c)
    local d=item("half",{category="pdf",raw_source_url="https://invalid.test/pdf"})
    c:ingest({d,item("safe"),item("full",{category="pdf"})})
    local function interrupted(q)
        write(q.path,"%PDF-1.6")
        return {code=0,status="paused",reason="Paused"}
    end
    f:save(d,interrupted)
    local partial=c.db:one("SELECT staging FROM files WHERE id='half'").staging
    local other=f.root.."/other.part"
    write(other,"unknown")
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
    c.config:set("library","locations",{"inbox"})
    c:ingest({item("older",{location="archive"}),item("web",{location="feed"})})
    f:fail("older","failed")
    sync(c,function()return listed({item("text"),item("absent"),item("failed")})end)
    eq(f:retry("active"),0)
    eq(f:retry("manual"),0)
    f:pin("web",true)
    f:fail("failed","original unavailable")
    f:save(item("text",{html_content="<img src='http://a'>Body"}))
    assert(c:detail("text").media>0)
    eq(c:page({preset="missing",scope="active"}).count,3)
    eq(c:page({preset="partial",scope="active"}).count,1)
    eq(c:page({preset="failed",scope="active"}).count,1)
    local file=f:readable("text")
    local bytes=read(file)
    eq(f:verify({}),0)
    local count,why=f:verify({},function()return nil end)
    eq(count,0)
    eq(why.status,"paused")
    f.free=function()return 256*1024*1024 end
    eq(f:save(item("absent",{html_content="Body"})),nil)
    eq(c:detail("absent").state,nil)
    eq(f:readable("text"),file)
    eq(read(file),bytes)
    os.remove(file)
    eq(f:verify({}),1)
    eq(c:page({preset="missing",scope="active"}).count,4)
    eq(#f:jobs("active",10),2)
    eq(c:detail("text").state,"missing")
    eq(f:retry("active"),1)
    eq(f:jobs("active",1,"failed")[1].id,"failed")
    eq(c:detail("older").state,"failed")
    f:pin("older",true)
    eq(f:retry("manual"),1)
    eq(f:jobs("manual",1,"older")[1].id,"older")
    c:close()
end)

test("local removal rechecks protections and releases only unmodified covers",function()
    local c=catalog()
    local f=files(c)
    local sidecar={}
    f.checks.protected=function(path)return sidecar[path] end
    for _,id in ipairs({"pinned","notes","active","changed","sidecar"}) do
        local d=item(id,{html_content="Contents of "..id})
        c:ingest({d})
        assert(f:save(d))
    end
    local baseline=f:usage()
    local d=item("delete",{html_content="unread",image_url="https://example.test/cover.png"})
    c:ingest({d})
    local png=pngHeader(256,256)
    local function dl()return {code=200,body=png} end
    assert(f:save(d,dl))
    local old=c:detail(d.id).cover
    eq(f:usage(),c:detail(d.id).bytes+#png+baseline)
    local path=f:readable("delete")
    f:pin("pinned",true)
    c:edit("notes","notes","State")
    c:capture(f:readable("active"),nil,0.2)
    write(f:readable("changed"),"Changed")
    sidecar[f:readable("sidecar")]=true
    for _,id in ipairs({"pinned","notes","active","changed","sidecar"}) do
        assert(not f:removable(id),id)
    end
    local approved=f:removable("delete")
    assert(approved)
    f:pin("delete",true)
    assert(not f:removeCopy(approved))
    f:pin("delete",false)
    assert(f:removeCopy(approved))
    eq(io.open(path),nil)
    eq(c:detail("delete").state,"removed")
    eq(c:detail("delete").title,"A day delete")
    eq(#f:jobs("active",1,"delete"),0)
    eq(c:status().edits,1)
    eq(f:copyCount(),5)
    eq(io.open(old,"rb"),nil)
    eq(c:detail(d.id).cover,nil)
    eq(f:usage(),baseline)
    f:pin(d.id,true)
    eq(f:jobs("manual",1)[1].id,"delete")
    assert(f:save(d,dl))
    f:pin(d.id,false)
    local current=c:detail(d.id).cover
    assert(current~=old)
    write(current,"changed")
    assert(f:removeCopy(f:removable(d.id)))
    assert(io.open(current,"rb")):close()
    eq(c:detail(d.id).cover,nil)
    eq(f:usage(),baseline)
    c:close()
end)

test("rotation keeps unfinished and annotated copies and rechecks after hashing",function()
    local c=helpers.disk()
    c.config:set("downloads","archived_count",1)
    local f=files(c)
    local paths={}
    for _,id in ipairs({"newest","reading","bookmark","highlight","unknown","finished","during"}) do
        local d=item(id,{location="archive",html_content=id})
        if id=="newest" then d.last_moved_at="2025-04-01T00:00:00Z" end
        paths[id]=helpers.saved(c,d)
        if id~="newest" and id~="during" then f:opened(paths[id]) end
    end
    c:capture(paths.reading,{},0.42)
    c:capture(paths.bookmark,{{page=3}},1)
    c:capture(paths.highlight,{{drawer="lighten",pos0="a",text="quote"}},1)
    c:capture(paths.unknown,nil,1)
    c:capture(paths.finished,{},1)
    c:close()

    c=helpers.disk()
    f=files(c)
    f.checks.protected=function(path,unmarked)return path==paths.finished and not unmarked end
    local during=assert(f:removable("during"))
    local removed=f:removeCopy(during,true,function(_,hash)
        c:capture(paths.during,{{page=1}},1)
        return hash()
    end)
    assert(not removed)
    f:trim()
    eq(c:detail("finished").state,"idle")
    eq(io.open(paths.finished),nil)
    for id,path in pairs(paths) do
        if id~="finished" then eq(f:readable(id),path) end
    end
    eq(#c:pendingMarks(),1)
    c:close()
end)

test("download limits accept decimal commas and enforce article, image and original caps",function()
    local c=catalog()
    local f=files(c)
    local w=helpers.widget(c,f)
    local answer="7,5"
    function w:input(_,_,fn)fn(answer)end
    w:editLimit("article_mb")
    eq(c.config.downloads.article_mb,7.5)
    answer="6.5"
    w:editLimit("images_mb")
    eq(c.config.downloads.images_mb,6.5)
    answer="6.55"
    w:editLimit("images_mb")
    eq(c.config.downloads.images_mb,6.5)
    answer="1"
    w:editLimit("article_mb")
    w:editLimit("original_mb")
    answer="0"
    w:editLimit("images_mb")
    eq(c.config.downloads.images_mb,0)
    local pdf=item("doc",{category="pdf",source_url="https://example.invalid/test.pdf"})
    local article=item("giant",{html_content=string.rep("x",1024*1024)})
    local plain=item("plain",{image_url="https://example.invalid/cover",
        html_content='<img src="https://example.invalid/image">Body'})
    c:ingest({pdf,article,plain})
    assert(not f:save(article))
    eq(f:readable(article.id),nil)
    c.config:set("downloads","article_mb",2)
    assert(f:save(article))
    assert(f:save(plain,function(q)
        eq(q.url,plain.image_url)
        return {code=200,body=pngHeader(256,256)}
    end))
    assert(c:detail(plain.id).cover)
    assert(not f:save(pdf,function(q)
        eq(q.cap,1024*1024)
        return {code=0,oversize=true,reason="Response too large"}
    end))
    eq(f:readable(pdf.id),nil)
    c:close()
end)

test("inline images have a separate budget and skipped images preserve article text",function()
    local c=catalog()
    local f=files(c)
    c.config:set("downloads","images_mb",3)
    local d=item("photos",{image_url="https://images.invalid/cover",
        html_content=string.rep('<img src="https://images.invalid/x" alt="Alt">',3)..
            '<img src="file:bad">Article body'})
    c:ingest({d})
    local expected={3072,1536,768,6144}
    local sizes={1536,768,128}
    local calls=0
    local png=pngHeader(256,256)
    assert(f:save(d,function(q)
        calls=calls+1
        eq(q.op,"image")
        eq(q.url,calls==4 and d.image_url or "https://images.invalid/x")
        eq(q.cap,expected[calls]*1024)
        if calls==4 then return {code=200,body=png} end
        if calls==3 then return {code=0,bytes=sizes[calls]*1024} end
        return {code=200,body=png..string.rep("0",sizes[calls]*1024-#png)}
    end))
    eq(calls,4)
    local row=c:detail("photos")
    assert(row.cover)
    eq(row.media,2)
    eq(f:counts("active").partial,1)
    local text=read(f:readable("photos"))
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
