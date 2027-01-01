-- Tag names are independent of the article preview window. Publish each page
-- offline, retaining old suggestions until the last page has been received.
local json=require("dkjson")
return function(sync)
    local c,plan=sync.c,sync.plan
    if plan.kind~="refresh" and not plan.tagCursor and os.time()-(c:state("tags_updated") or 0)<86400 then return end
    local seen={}
    repeat
        local rows,r=sync:page({op="tags",cursor=plan.tagCursor,label="Updating tag list"},"name")
        if not rows then return r end
        local cursor=r.data.nextPageCursor
        if cursor==json.null or cursor=="" then cursor=nil end
        if cursor then
            if type(cursor)~="string" or cursor==plan.tagCursor or seen[cursor] then return sync:failure("Invalid tag cursor") end
            seen[cursor]=true
        end
        c.db:transaction(function()
            if not plan.tagCursor then c.db:query("UPDATE reader_tags SET seen=0") end
            for _,tag in ipairs(rows) do
                c.db:query("INSERT OR REPLACE INTO reader_tags VALUES(?,1)",tag.name)
            end
            if not cursor then
                c.db:query("DELETE FROM reader_tags WHERE seen=0")
                c:saveState("tags_updated",os.time())
            end
            plan.tagCursor=cursor
            sync:checkpoint()
        end)
    until not plan.tagCursor
end
