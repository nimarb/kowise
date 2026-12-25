-- Loaded only by the local preview. Never ship this patch to the device.
local root=os.getenv("KOWISE_PREVIEW")
if not root or root~=require("datastorage"):getDataDir() then return end
local UI=require("ui/uimanager")
G_reader_settings:saveSetting("home_dir",root.."/books")
G_reader_settings:saveSetting("extra_plugin_paths",{root.."/plugins"})

-- A sample ID must never reach Reader, even if someone changes Stay offline.
require("userpatch").registerPatchPluginFunc("kowise",function(plugin)
    local function previewOnly(self)
        self:notice("This preview uses sample articles. Readwise sign-in and sync are disabled.")
    end
    local start=plugin.start
    function plugin:start(w,kind,ids)
        local counts=kind=="prepare" and self.files:counts(self.catalog.config.downloads.selection)
        if kind=="verify" or kind=="index" or kind=="export" or counts and counts.eligible+counts.retryable==0 then
            return start(self,w,kind,ids)
        end
        if kind=="resume" then
            local plan=self.catalog:state("paused_job")
            if plan and not require("kowise/operations").online(plan) then return start(self,w,kind,ids) end
        end
        if w and kind=="sync" then w:push("sync") return end
        previewOnly(self)
    end
    plugin.setToken=previewOnly
    plugin.saveLink=previewOnly
end)

local samples={
    {"The last train to the coast","travel","On the platform in the rain, I counted three bicycles, two dogs and a cello. The six of us who had tickets for the coast had been sitting on different benches for almost an hour. When the station clock stopped, we finally started talking."},
    {"Why some maps are easier to read","design","A river runs down the middle of the map on my desk. In the actual town it curves away to the north. The cartographer has moved the water a little to make room for the names of all six bridges."},
    {"What a notebook remembers","writing","There is a shopping list on the back of the first page of my journal. The dates and times of the trip are long gone from memory. The price of a plum in August is right there in blue ink."},
    {"A pocket guide to reading the wind","nature","Watch the leaves at the very top of the tree. Before the wind reaches the bench in the garden, the silver underside of each leaf turns toward the sun."},
    {"Building a library that fits in a backpack","reading","When I packed for the walk I chose four books. By the second morning I had read the first two chapters of each, and developed a keen interest in the weight of paper."},
    {"The quiet work of a night baker","food","At three the windows are black mirrors. The first light in the kitchen comes from an oven, and the first sound from the loose wheel of a rack full of bread."},
    {"Sketches from the ferry","travel","On the crossing I tried to draw the harbor from the stern. Every time I looked up from the paper there was another warehouse to fit between the lighthouse and the hill."},
    {"Making time for a second draft","writing","I left the manuscript beside the kettle. Each morning, in the time it took the water to boil, I crossed out one sentence and read the paragraph aloud."},
    {"A small garden above the street","nature","The planter by the kitchen door gets three hours of sun. A single tomato plant has made the most of them, winding up the railing toward the balcony upstairs."},
    {"How a printed page finds its rhythm","design","A page of type is also a collection of narrow white paths. Turn it upside down and the paths are easier to see."},
    {"A winter walk through the orchard","nature","The snow under each tree was marked with a circle of tiny footprints. From the gate the whole orchard looked like a sheet of music."},
    {"Inside the railway lost property office","travel","An umbrella is easy to lose and almost impossible to describe. The clerk opened a cupboard and showed me twenty black ones, arranged by the shape of the handle."},
    {"The first fifty meters of a long swim","outdoors","The lake looked perfectly still from the road. At water level every small ripple was a hill, and the jetty on the far bank had disappeared."},
    {"Letters from a secondhand bookshop","reading","The owner kept a drawer for things found between the pages. Twice a year she put them in the window, alongside a short note inviting people to claim them."},
}
local function seed(plugin)
    local c=plugin.catalog
    if c:state("sample_library") then return end
    c.config:set("sync","offline",true)
    c.config:set("library","locations",{"inbox","later","archive","shortlist"})
    local rows={}
    for i,story in ipairs(samples) do
        local tag=story[2]
        local body='<p style="font-size:44px;color:red">'..story[3]..'</p>'
        if i==1 then
            body=body..[[
<h2 style="font-size:8px">An unexpected delay</h2>
<p>The cellist had a concert in a town further along the line. She knew the route by heart. <em>Look out on the left</em>, she told us, <em>just after the second tunnel.</em></p>
<p>The first train to arrive was a freight train. The station shook for a full minute. Then came a little two-carriage train with yellow doors, and we climbed aboard.</p>
<blockquote>Some journeys only begin when the timetable stops making sense.</blockquote>
<p>I sat facing backwards. In the glass I could see the other passengers watching the same dark hillside. Just before the tunnel the cellist tapped my shoulder.</p>
<h3>On the other side</h3>
<p>For a moment all I saw was my own face. Then the window filled with <strong>light</strong>. The tracks ran along a ledge over the sea. Far below us a fishing boat was drawing a long white line across the water.</p>
<p>At the next station the cellist got off. We waved to her through the glass. The rain had stopped, and a man on the platform was trying to fit a very large bunch of flowers into the basket of a bicycle.</p>
<h2>The end of the line</h2>
<p>My stop was the last one. I had booked a room above the post office, which turned out to be one end of a blue house with two front doors. The brass number on the left door was polished almost flat. A card in the window said to collect the key at the shop across the road.</p>
<p>The shop was closed. There was another card on the glass. It said that the key was under the mat, but failed to mention which one. While I considered the possibilities, the woman who had been travelling with the dogs came around the corner carrying a loaf of bread.</p>
<p>She put the loaf on the windowsill and lifted the mat with one foot. The dogs were very interested in the bread. I was very interested in the key.</p>
<p>From the landing I could see the back of the station. A pair of yellow doors stood open under a light. Someone in a blue coat was walking down the empty carriage, folding newspapers and putting them under one arm.</p>
<h2>The morning train</h2>
<p>At breakfast I asked the postmaster how often the train ran late. He thought for a while. Then he took a timetable out of his pocket and drew two circles on the back of it. One was the face of the clock at the station where we had waited. The other was the face of his watch.</p>
<p>There was a difference of forty minutes. The station clock had been losing time all summer. Every week someone went up a ladder to put it right, and every week the distance between the two hands grew a little larger.</p>
<p>On my way home I bought a ticket for the earlier train. In the waiting room I found the cellist eating an apple. I put my bag down beside her and asked how the concert had gone.</p>
<p>“Beautifully,” she said. “Did you see the boat?”</p>]]
        end
        local when=os.date("!%Y-%m-%dT%H:%M:%SZ",os.time()-i*i*3600)
        rows[i]={id="sample-"..i,title=story[1],author="Kowise sample",site_name="Field Notes",
            html_content=body,category="article",tags={tag,i%3==1 and "shortlist" or "weekend"},
            saved_at=when,location=i<=10 and "new" or i<=12 and "later" or "archive",
            notes="",reading_progress=0,word_count=select(2,body:gsub("%S+",""))}
    end
    c:ingest(rows)
    for _,article in ipairs(rows) do assert(plugin.files:save(article)) end
    c:saveState("sample_library",true)
end

UI:nextTick(function()
    local fm=require("apps/filemanager/filemanager").instance
    if not fm or not fm.kowise then
        print("Kowise preview could not start. Check the plugin in KOReader’s plugin manager.")
        return
    end
    local plugin=fm.kowise
    plugin:connect()
    seed(plugin)
    plugin:onOpenKowise()
    assert(plugin.browser,"Kowise failed to open")

    -- Exercise the same coroutine, worker and page navigation as a transfer.
    -- The worker only sleeps. No token, HTTP, file writes or account changes.
    local Browser=require("kowise/browser")
    function Browser:quickSync() self:push("sync") end
    local sync=Browser.sync
    function Browser:sync()
        local title,rows=sync(self)
        if not self.host.transfer and not self.catalog:state("paused_job") then
            rows[1]={title="Try transfer demo",sub="Simulate 8 downloads while you read · offline",tap=function()
                require("kowise/transfer").run(self.host,function(job,active)
                    job.pauseMessage="Demo paused · restart from Sync"
                    local worker=require("kowise/runner").worker(nil,active,job,function()
                        require("socket").sleep(2)
                        return {code=200}
                    end)
                    for i=1,8 do
                        if not worker({op="demo",completed=i-1,total=8,label="Demo · Downloading "..i.." of 8"},0) then break end
                    end
                    return {message="Demo complete · no files changed"}
                end)
            end}
        end
        return title,rows
    end
    print("Kowise preview ready")
end)
