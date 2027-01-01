local Operations=require("kowise/operations")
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
        add("manual","Only queued and pinned items")
        return "Download selection",rows
    end
    local changesTitle="Unsynced Changes"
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
        return changesTitle,rows,page,pages
    end
    function Browser:review(op)
        op=self.catalog:change(op.id,op.field)
        if not op then return "Change details",{row("Change already resolved")} end
        local rows={row("Compare "..op.field,op.reason or op.state,function()
            self:text("Compare changes",self.catalog:detail(op.id).title.."\n\nOriginal\n"..op.base..
                "\n\nKindle\n"..op.wanted.."\n\nReader\n"..(op.observed or "Not checked"))
        end)}
        local function resolve(keep)
            if not self.catalog:resolve(op,keep) then
                self:rebuild()
                self.host:notice("This change was updated. Check the latest values before deciding.")
                return
            end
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
        elseif self.catalog.config.sync.airplane_mode then self:push("sync")
        else self.host:start(self,"sync") end
    end

    function Browser:sync()
        local c,h=self.catalog,self.host
        local backlog=c:status()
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
            add("Sync now",c.config.sync.airplane_mode and "Airplane mode is enabled" or "Last success: "..stamp(last and last.time),
                function()h:start(self,"sync")end)
        end
        local record=c:state("last_transfer") or {}
        if c.config.sync.airplane_mode then add("Airplane mode","Open sync settings",function()self:push("syncSettings")end) end
        if not h.transfer and not paused then
            local scope=c.config.downloads.selection
            local counts=self.files:counts(scope)
            add(Operations.names.prepare,(counts.total-counts.ready).." missing ("..scopes[scope]..")",function()
                local message=("%d of %d missing. Download up to %d copies, including retries, then verify this selection? No uploads or refresh."):format(
                    counts.total-counts.ready,counts.total,counts.eligible+counts.retryable)
                h:confirm(message,function()h:start(self,"prepare")end)
            end)
        end
        add(changesTitle,("%d waiting, %d for review, %d local only"):format(backlog.waiting,backlog.review,backlog.localOnly),
            function()self:push("activity")end)
        add("Sync diagnostics",record.message or "Last success, errors and retry",
            function()self:push("diagnostics")end)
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
