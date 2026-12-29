local Operations=require("kowise/operations")
local Options=require("kowise/options")
local Selection=require("kowise/selection")
return function(Browser,row,scopes)
    function Browser:selection()
        local rows={}
        local function add(scope,sub)
            rows[#rows+1]=row(scopes[scope],sub,function()
                if self.host.transfer then self.host:pauseTransfer() end
                self.catalog.config:set("downloads","selection",scope)
                self:onBack()
            end)
        end
        local feed=Selection.autoDownloadFeed(self.catalog.config)
        add("active",feed and "Inbox, Later, Shortlist and Feed" or "Inbox, Later and Shortlist")
        add("library","Also prepare loaded Archive items")
        add("shortlist","Starred active items and Shortlist location")
        add("trip","Frozen via Filter → Prepare this view")
        add("manual","Only queued and pinned items")
        return "Download selection",rows
    end
    function Browser:downloads()
        local scope=self.catalog.config.downloads.selection
        local counts=self.files:counts(scope)
        local free=self.files.free()
        local space=free and math.floor(free/1048576).." MiB free" or "Storage unavailable"
        local function list(preset,ready)
            self:setView({preset=preset,scope=scope,ready=ready,sort="saved"})
        end
        return "Downloads",{
            row(counts.ready.." readable",math.ceil(counts.bytes/1048576).." MiB saved, "..space,function()list(nil,true)end),
            row((counts.total-counts.ready).." still needed",scopes[scope].." (includes pins and queue)",function()list("missing")end),
            row(counts.failed.." failed or missing","Tap an item to see why",function()list("failed")end),
            row(counts.partial.." with missing media","Text available offline",function()list("partial")end),
            row("Storage reserve","Keep at least 256 MiB free",function()
                self:text("Storage",space.."\n\nDownloads stop before the 256 MiB reserve. Archive, sync and changes to your selection leave existing files intact.")
            end),
        }
    end
    function Browser:activity()
        local rows={}
        local list,page,pages=self.catalog:reviewPage(self.sheet_page,self.capacity)
        for _,op in ipairs(list) do
            if op.field then
                local status=op.field..": "..self.catalog:changeLabel(op)
                if op.reason and op.reason~="" then status=status.." ("..op.reason..")" end
                rows[#rows+1]=row(op.title,status,function()
                    self:push("review",op)
                end)
            else
                rows[#rows+1]=row(op.passage or "Highlight",self.catalog:changeLabel(op),function()self:push("passage",op)end)
            end
        end
        return "Changes",rows,page,pages
    end
    function Browser:review(op)
        local rows={row("Compare "..op.field,op.reason or op.state,function()
            self:text("Compare changes",self.catalog:detail(op.id).title.."\n\nOriginal\n"..op.base..
                "\n\nKindle\n"..op.wanted.."\n\nReader\n"..(op.observed or "Not checked"))
        end)}
        local function resolve(keep)
            self.catalog:resolve(op.id,op.field,keep)
            self:onBack()
        end
        if op.state=="review" then
            rows[#rows+1]=row("Use Reader version",op.observed or "Unknown",function()
                self.host:confirm("Discard the pending Kindle change to "..op.field.."?",function()resolve(false)end)
            end)
            if op.observed and op.observed~="null" and op.field~="tags" then
                rows[#rows+1]=row("Keep Kindle change",op.wanted,function()
                    self.host:confirm("Queue your Kindle version against this Reader value?",function()resolve(true)end)
                end)
            end
        elseif op.state=="queued" then
            rows[#rows+1]=row("Cancel pending edit","Return to the latest Reader value",function()
                self.host:confirm("Cancel this local edit?",function()
                    if self.catalog:matchesChange(op) then self.catalog:setChange(op,nil) end
                    self:onBack()
                end)
            end)
        end
        return "Change details",rows
    end

    local function stamp(t)
        return t and os.date("%d %b %H:%M",t) or "Never"
    end
    function Browser:quickSync()
        if self.host.transfer then self:push("sync")
        elseif self.catalog:state("paused_job") then self.host:resumeTransfer()
        elseif self.catalog.config.sync.offline then self:push("sync")
        else self.host:start(self,"sync") end
    end

    function Browser:sync()
        local c,h=self.catalog,self.host
        local scope=c.config.downloads.selection
        local counts,backlog=self.files:counts(scope),c:status()
        local last,paused=c:state("last_success"),not h.transfer and c:state("paused_job")
        local rows={}
        local function add(title,hint,tap)rows[#rows+1]=row(title,hint,tap)end
        if h.transfer then
            add("Pause transfer",h.transfer.text,function()h:pauseTransfer()end)
        elseif paused then
            add("Resume",Operations.names[paused.kind],function()h:resumeTransfer()end)
            add("Discard paused task","Keep completed files and unsent changes",function()
                h:confirm("Forget this task? Saved files and edits stay on this Kindle.",function()
                    if h.transfer then return end
                    Operations.discard(c)
                    h:dismissTransfer()
                end)
            end)
        else
            add("Sync now",c.config.sync.offline and "Stay offline is enabled" or "Last success: "..stamp(last and last.time),
                function()h:start(self,"sync")end)
        end
        local record=c:state("last_transfer") or {}
        if paused and record.message=="Storage budget reached" then
            add("Review downloads","Storage budget reached. Choose what to keep",function()self:push("cleanup",{})end)
        end
        if c.config.sync.offline then add("Stay offline","Open sync settings",function()self:push("syncSettings")end) end
        add(counts.ready.." of "..counts.total.." ready",counts.queued.." queued, "..counts.failed.." failed, "..counts.partial.." text only",
            function()self:push("downloads")end)
        if not h.transfer and not paused then
            add("Prepare for offline reading",(counts.total-counts.ready).." missing ("..scopes[scope]..")",function()
                local n=Options.downloadLimit(c.config)
                local message=("%d of %d missing. Download up to %d copies, including retries, then verify this selection? No uploads or refresh."):format(
                    counts.total-counts.ready,counts.total,math.min(counts.eligible+counts.retryable,n))
                h:confirm(message,function()h:start(self,"prepare")end)
            end)
        end
        add("Pending & review",("%d waiting, %d for review, %d local only"):format(backlog.waiting,backlog.review,backlog.localOnly),
            function()self:push("activity")end)
        add("Sync diagnostics",record.message or "Last success, errors and retry",
            function()self:push("diagnostics")end)
        add("Settings","Account, library, downloads and sync",function()self:push("settings")end)
        add("Storage","Review copies and storage budget",function()self:push("storage")end)
        if not h.transfer and not paused then
            add("Verify downloads","Check all saved copies locally",function()h:start(self,"verify")end)
            add("Export notes to Markdown","Local backup only (no uploads)",function()
                h:confirm("Save document notes and local highlights as a plain-text Markdown file in the Kowise library folder?",
                    function()h:start(self,"export")end)
            end)
            add("Recheck library","Restart inventory within your limits",function()h:start(self,"refresh")end)
        end
        if c:state("last_export") then
            add("Last Markdown export","Show file location",function()self:text("Export location",c:state("last_export"))end)
        end
        return "Offline & sync",rows
    end

    function Browser:diagnostics()
        local c=self.catalog
        local last,record=c:state("last_success"),c:state("last_transfer")
        local scope=c.config.downloads.selection
        local counts=self.files:counts(scope)
        local untilTime=math.max(c:state("cooldown") or 0,self.host.transfer and self.host.transfer.waitUntil or 0)
        if untilTime>os.time() and self.timerFor~=untilTime then
            self.timerFor=untilTime
            require("ui/uimanager"):scheduleIn(math.min(5,untilTime-os.time()),function()
                self.timerFor=nil
                if self.mode=="diagnostics" and not self.closed then self:rebuild() end
            end)
        end
        local rows={
            row("Last successful sync",stamp(last and last.time),function()self:text("Last successful sync",last and last.message or "No sync yet")end),
            row("Last transfer",record and record.message or "None",function()
                self:text("Last transfer",record and (stamp(record.time).."\n"..Operations.names[record.kind].."\n"..record.message) or "None")
            end),
            row("Rate limit",untilTime>os.time() and ("Wait "..(untilTime-os.time()).." s") or "Ready",function()self:rebuild()end),
            row("Failed or missing",scopes[scope]..": "..counts.failed,function()
                self:setView({preset="failed",scope=scope,sort="saved"})
            end),
            row("Retry failed downloads","Queue eligible failures for next sync",function()
                local n=self.files:retry(scope)
                self:rebuild()
                self.host:notice(n.." failed downloads queued")
            end),
        }
        return "Sync diagnostics",rows
    end
end
