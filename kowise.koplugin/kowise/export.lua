-- Stream a private, local Markdown backup. Only visible note text, the
-- article title and local annotations are selected. No settings or URLs.
local Export={}
-- Keep article titles, passages and notes literal in Markdown viewers.
local function literal(s)
    s=s:gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;")
    return (s:gsub("\r\n","\n"):gsub("\r","\n"):gsub("([\\`*_{}%[%]()#+!|~%-])","\\%1"))
end
local function quote(s)
    return "> "..literal(s):gsub("\n","\n> ").."\n\n"
end

function Export.write(c,root,step)
    local suffix=c.db:one("SELECT lower(hex(randomblob(5))) AS id").id
    local path=root.."/Kowise-notes-"..os.date("%Y%m%d-%H%M%S").."-"..suffix..".md"
    local tmp=path..".part"
    local file=io.open(tmp,"wb")
    if not file then return {error="Cannot create Markdown file. Check storage."} end
    local count=0
    local function write(s)assert(file:write(s))end
    local function run()
        write("# Kowise notes\n\n")
        local after=""
        while true do
            local docs=c.db:query([[SELECT id,title,notes FROM documents d WHERE id>? AND
                (coalesce(notes,'')!='' OR EXISTS (SELECT 1 FROM notebook n WHERE n.parent=d.id
                AND status!='remote' AND has_anchor=1)) ORDER BY id LIMIT 25]],after)
            if #docs==0 then break end
            for _,doc in ipairs(docs) do
                after=doc.id
                write("## "..literal(doc.title):gsub("\n+"," ").."\n\n")
                if doc.notes and doc.notes~="" then write(quote(doc.notes)) end
                local key=""
                repeat
                    local marks=c.db:query([[SELECT key,passage,note FROM notebook
                        WHERE parent=? AND status!='remote' AND has_anchor=1 AND key>?
                        ORDER BY key LIMIT 50]],doc.id,key)
                    for _,m in ipairs(marks) do
                        key=m.key
                        write(quote(m.passage or ""))
                        if m.note and m.note~="" then write(quote("Note — "..m.note)) end
                    end
                    if #marks<50 then break end
                    if step and not step(count) then return false end
                until false
                count=count+1
            end
            if step and not step(count) then return false end
        end
        return true
    end
    local ok,done=pcall(run)
    local closed=file:close()
    if not ok or not done or not closed or count==0 or not os.rename(tmp,path) then
        os.remove(tmp)
        if ok and done and closed and count==0 then return {message="No notes to export"} end
        return {error=ok and not done and "Paused" or "Export stopped. Check storage."}
    end
    return {message="Exported notes from "..count.." articles",path=path}
end
return Export
