-- Shared settings metadata for the catalog, menus and transfer policy.
local Options={}
Options.locations={new="Inbox",later="Later",archive="Archive",all="All",feed="Feed",shortlist="Shortlist"}
Options.maxTabs=5
Options.tabs={
    triage={"new","feed","later","archive","all"},
    classic={"later","feed","archive","all"},
    shortlist={"later","feed","shortlist","archive","all"},
}
Options.feedModes={triage="Triage",read="Read"}
Options.scopes={active="Active library",library="Active + Archive",shortlist="Shortlist only",manual="Manual"}
Options.sorts={saved="Saved",moved="Moved",published="Published",opened="Opened",
    length="Length",title="Title",author="Author",category="Type",progress="Progress"}
Options.flags={
    offline={group="sync","Stay offline","Block Kowise network requests without changing Wi-Fi"},
    auto_archive={group="reading","Auto-archive finished articles","When KOReader marks a saved copy Finished",
        "Archive when KOReader marks an article Finished? This includes automatic status changes. Archived download limits apply. Uploading moves is optional."},
    compact={group="library","Compact list","More titles, no covers"},
    large_text={group="library","Larger text","Fewer items per page"},
    continue_reading={group="library","Continue reading","Show the most recent unfinished article",default=true},
    upload_edits={group="sync","Upload moves, tags and article notes","Manual sync includes seen status",
        "Send pending moves, seen status, tags and document notes on Sync? Check local drafts in Sync details first."},
    upload_highlights={group="sync","Upload highlights and notes to Readwise","Passages and their notes from Kowise copies",
        "Send captured passages and their notes on Sync?"},
    reading_position={group="sync","Sync reading position","Both ways for Kowise articles and EPUBs",
        "Resume at the furthest position on sync or open? Reader uses an approximate percentage. PDFs stay local."},
    simplify_formatting={group="reading","Simplify article formatting","Uniform text size and color in new articles",default=true},
    external={group="downloads","Allow external downloads","Publishers for images and missing PDFs",
        "Allow requests to publishers and image servers? They may learn what you read. Your token stays with Readwise.",default=true},
}
Options.swipes={page="Turn page",archive="Archive",later="Move to Later",download="Download"}
Options.limits={
    preview_limit={group="library",title="Preview limit",prompt="Previews per batch for Library and Feed",default=100},
    recent_count={group="downloads",title="Number of recent articles kept downloaded",default=50},
    archived_count={group="downloads",title="Number of archived articles kept downloaded",default=5},
    storage_mb={group="downloads",title="Set storage budget",min=0,max=1048576,default=0},
    article_mb={group="downloads",title="Max article file size",min=1,max=16,default=15,hint="HTML with embedded images"},
    images_mb={group="downloads",title="Image budget per article",min=0,max=8,default=6,hint="0 disables inline images"},
    original_mb={group="downloads",title="Max PDF or EPUB size",min=1,max=128,default=32,hint="Per original file"},
}
function Options.validLimit(key,n)
    if type(n)~="number" then return false end
    local rule=Options.limits[key]
    if not rule.max then return n>=0 and n<=1000000 and n%1==0 end
    return n>=rule.min and n<=rule.max and (n*10)%1==0
end
function Options.bytes(mib)
    return math.floor(mib*1024*1024)
end
function Options.tagName(value)
    if type(value)~="string" or value:find("%c") then return "" end
    return value:match("^%s*#?%s*(.-)%s*$")
end
return Options
