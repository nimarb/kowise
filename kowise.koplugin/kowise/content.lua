-- Reconstruct a small passive HTML vocabulary. Never copy arbitrary attributes.
local Options=require("kowise/options")
local Content={}
local allowed={}
for name in ("p div span section article aside h1 h2 h3 h4 h5 h6 strong b em i u s sup sub pre code blockquote ul ol li dl dt dd table thead tbody tr th td figure figcaption br hr a"):gmatch("%S+") do
    allowed[name]=true
end
local skip={script=true,style=true,head=true,iframe=true,object=true,svg=true,noscript=true}
local function escape(s)
    return (s:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"):gsub('"',"&quot;"))
end
local function attr(tag,name)
    local _,v=tag:match("%s"..name.."%s*=%s*(['\"])(.-)%1")
    if v then return (v:gsub("&amp;","&")) end
end

local style="<style>a[href]{color:inherit;text-decoration:underline}"..
    "sup,sub,code,pre,figure,figcaption,blockquote,table,th,td{font-size:inherit}"..
    "pre{white-space:pre-wrap}</style>"

function Content.article(raw,image,formatting,cap)
    local plain=formatting~=false
    local body=raw.html_content
    if type(body)~="string" or #body>Options.bytes(Options.limits.article_mb.max) then return nil,"Missing or oversized article" end
    local title=escape(type(raw.title)=="string" and raw.title or "Untitled")
    local pictures={}
    local parts={'<!DOCTYPE html><html><head><meta charset="utf-8"><title>',title,
        '</title>',plain and style or '', '</head><body>',
        plain and '<p><strong>' or '<h1>',title,plain and '</strong></p>' or '</h1>'}
    if type(raw.author)=="string" then parts[#parts+1]="<p><em>"..escape(raw.author).."</em></p>" end
    local pos,hidden,has_text,omitted=1,nil,false,0
    local function text(value)
        if hidden or value=="" then return end
        parts[#parts+1]=value:gsub("<","&lt;")
        if value:find("%S") then has_text=true end
    end
    while pos<=#body do
        local first,last,tag=body:find("(<[^<>]*>)",pos)
        if not first then text(body:sub(pos)) break end
        text(body:sub(pos,first-1))
        pos=last+1
        local close,name=tag:match("^<%s*(/?)%s*([%w]+)")
        name=(name or ""):lower()
        if hidden then
            if close=="/" and name==hidden then hidden=nil end
        elseif close=="" and skip[name] and not tag:match("/%s*>$") then
            hidden=name
        elseif name=="img" and close=="" then
            local alt=attr(tag,"alt")
            local url=image and attr(tag,"src")
            parts[#parts+1]=alt and alt~="" and "<em>["..escape(alt).."]</em>" or ""
            if url then pictures[#pictures+1]={index=#parts,url=url} end
            omitted=omitted+1
        elseif plain and name:match("^h[1-6]$") then
            -- KOReader's HTML defaults span 0.67em to 2em for headings.
            -- Use weight instead, even with embedded styles disabled.
            parts[#parts+1]=close=="" and "<p><strong>" or "</strong></p>"
        elseif allowed[name] or not plain and name=="small" then
            local href=name=="a" and close=="" and attr(tag,"href")
            if href and href:match("^https://[^%s]+$") then
                parts[#parts+1]='<a href="'..escape(href)..'">'
            else
                parts[#parts+1]="<"..close..name..">"
            end
        end
        if #parts>150000 then return nil,"Article too complex" end
    end
    if not has_text then return nil,"No readable article text" end
    parts[#parts+1]="</body></html>"
    -- Reserve all text first. An image that would crowd out the rest of the
    -- article keeps its alt text instead. Count encoded bytes in the file.
    local remaining=cap or math.huge
    for _,part in ipairs(parts) do remaining=remaining-#part end
    if remaining<0 then return nil,"Article exceeds file size limit",nil,true end
    for _,pic in ipairs(pictures) do
        local available=remaining+#parts[pic.index]-#'<img src="">'
        if available>0 then
            local data=image(pic.url,available)
            if data and #data<=available then
                parts[pic.index]='<img src="'..data..'">'
                remaining=available-#data
                omitted=omitted-1
            end
        end
    end
    return table.concat(parts),nil,omitted
end
-- Check PDF cross references without loading the complete document. Both
-- classic xref tables and compressed xref streams are legal.
function Content.original(path,kind)
    local f=io.open(path,"rb")
    if not f then return false end
    local head=f:read(160) or ""
    local n=f:seek("end")
    f:seek("set",math.max(0,n-4096))
    local tail=f:read(4096) or ""
    local ok=false
    if kind=="pdf" and head:match("^%%PDF%-%d%.%d") then
        local off=tonumber(tail:match("startxref%s+(%d+)%s+%%%%EOF%s*$"))
        if off and off>0 and off<n and f:seek("set",off) then
            local xref=f:read(2048) or ""
            ok=xref:match("^xref%s+%d+%s+%d+")~=nil or
                (xref:match("^%d+%s+%d+%s+obj")~=nil and xref:match("/Type%s*/XRef")~=nil)
        end
    elseif kind=="epub" then
        ok=head:sub(1,4)=="PK\003\004" and head:find("mimetypeapplication/epub+zip",1,true)~=nil
            and tail:find("PK\005\006",1,true)~=nil
    end
    f:close()
    return ok
end

-- KOReader's native PDF engine. Never enter ReaderUI or touch reading history.
function Content.probePdf(path)
    local doc,page
    local ok,valid=pcall(function()
        doc=require("ffi/mupdf").openDocument(path)
        if doc:needsPassword() or doc:getPages()<1 then return false end
        page=doc:openPage(1)
        return page~=nil
    end)
    if page then page:close() end
    if doc then doc:close() end
    return ok and valid
end

return Content
