local Device=require("device")
local Screen=Device.screen
local UIManager=require("ui/uimanager")
local InputContainer=require("ui/widget/container/inputcontainer")
local Geom=require("ui/geometry")
local GestureRange=require("ui/gesturerange")
local BB=require("ffi/blitbuffer")
local Text=require("ui/widget/textwidget")
local Box=require("ui/widget/textboxwidget")
local Image=require("ui/widget/imagewidget")
local Font=require("ui/font")
local BD=require("ui/bidi")
local floor=math.floor

local Panel=InputContainer:extend{covers_fullscreen=true,stop_events_propagation=true}
local function scale(n) return Screen:scaleBySize(n) end

function Panel:configure()
    self.dimen=Geom:new{x=0,y=0,w=Screen:getWidth(),h=Screen:getHeight()}
    if Device:hasKeys() then
        self.key_events.Back={{Device.input.group.Back}}
        self.key_events.NextPage={{Device.input.group.PgFwd}}
        self.key_events.PrevPage={{Device.input.group.PgBack}}
    end
    for _,ges in ipairs({"Tap","Hold","Swipe"}) do
        self.ges_events[ges]={GestureRange:new{ges=ges:lower(),range=self.dimen}}
    end
end

-- InputContainer routes keyboard and touch events to its first child.
function Panel:closeTagSearch()
    local field=self[1]
    if not field then return end
    self[1]=nil
    self.is_always_active=false
    field:onCloseKeyboard()
    field:onCloseWidget()
end

function Panel:onCloseDialog()
    self:closeTagSearch()
    self:rebuild()
end
Panel.onKeyboardClosed=Panel.onCloseDialog

function Panel:openTagSearch()
    local inset=scale(6)
    local field=require("ui/widget/inputtext"):new{
        parent=self,text=self.tagQuery or "",hint="Type to filter tags",
        width=self.dimen.w-2*(scale(16)+inset+1),height=scale(32),
        margin=0,padding=inset,bordersize=1,face=Font:getFace("cfont",18),scroll=true,
    }
    self[1]=field
    -- Keep receiving taps and hardware keystrokes while the keyboard is on top.
    self.is_always_active=true
    field.edit_callback=function()self:searchTags(field:getText())end
    field.enter_callback=function()if self[1]==field then self:onCloseDialog() end end
    field:onShowKeyboard()
    self.sheet_page=1
    self:rebuild()
end

function Panel:onKeyboardHeightChanged()
    self:rebuild()
end

function Panel:rebuild()
    if self.mode~="tags" then self:closeTagSearch() end
    local field=self[1]
    self.contentH=self.dimen.h-(field and field:getKeyboardDimen().h or 0)
    local library=self.mode=="library"
    local font=self.large and 1.18 or 1
    self.factor=font
    self.head,self.tabs,self.tools=scale(59),scale(48),scale(46)
    self.resumeDoc=library and self:resumeCandidate()
    if library and self.picks then self.tools=0 end
    self.resumeH=self.resumeDoc and scale(48) or 0
    self.start=self.head+(library and self.tabs+self.tools+self.resumeH or self.mode=="tags" and self.tabs or 0)
    if field then self.start=self.start+field:getSize().h+scale(12) end
    self.transferH=(self.host.transfer or self.host.transferResult) and scale(41) or 0
    local usable=self.contentH-self.start-self.transferH
    local footer=scale(50)
    local height=library and (self.compact and 78 or 98) or 69
    self.capacity=math.max(1,floor((usable-footer)/scale(height*font)))
    self.model=self:buildModel()
    self.foot=self.model.footer and footer or 0
    self.rowh=floor((usable-self.foot)/self.capacity)
    if self.shown then UIManager:setDirty(self,"ui") end
end

function Panel:updateTransfer(layout)
    if self.closed then return end
    if layout then self:rebuild() return end
    local d=self.dimen
    UIManager:setDirty(self,"ui",Geom:new{x=0,y=self.contentH-self.foot-self.transferH,w=d.w,h=self.transferH})
end

function Panel:onScreenResize()
    local searching=self[1]~=nil
    self:closeTagSearch()
    self:configure()
    if searching then self:openTagSearch() else self:rebuild() end
end
function Panel:onShow()
    self.shown=true
    UIManager:setDirty(self,"flashui")
end
function Panel:onCloseWidget()
    if self[1] then self[1]:onCloseKeyboard() end
    self[1]=nil
    self.closed=true
    if self.host.browser==self then self.host.browser=nil end
    UIManager:setDirty(nil,"flashui")
end
function Panel:onNextPage() self:turn(1) return true end
function Panel:onPrevPage() self:turn(-1) return true end
function Panel:onSwipe(_,g)
    local dir=BD.flipDirectionIfMirroredUILayout(g.direction)
    if self.mode=="library" and not self.picks and g.pos and (g.direction=="west" or g.direction=="east") then
        local i=floor((g.pos.y-self.start)/self.rowh)+1
        local article=self.model.rows[i]
        if article and article.article and self.catalog.config.library[g.direction=="west" and "swipe_left" or "swipe_right"]~="page" then
            self:invoke(function()self:swipeArticle(article.id,g.direction)end)
            return true
        end
    end
    if dir=="west" then self:turn(1)
    elseif dir=="east" then self:turn(-1)
    elseif dir=="south" then self:onBack() end
    return true
end
function Panel:touch(pos,held)
    for _,zone in ipairs(self.zones or {}) do
        if pos.x>=zone.x and pos.x<zone.x+zone.w and pos.y>=zone.y and pos.y<zone.y+zone.h then
            local action=held and zone.hold or zone.tap
            if action and (not held or zone.hold) then self:invoke(action) end
            return true
        end
    end
    return true
end
function Panel:onTap(_,g) return self:touch(g.pos,false) end
function Panel:onHold(_,g) return self:touch(g.pos,true) end

-- Resolve only visible rows. A font collection can contain several faces.
local function previewFace(name,point)
    local cre=require("document/credocument"):engineInit()
    local file,index=cre.getFontFaceFilenameAndFaceIndex(name)
    if not file then
        -- Some script fonts only ship an italic face.
        file,index=cre.getFontFaceFilenameAndFaceIndex(name,nil,true)
    end
    if file and index then return Font:getFace(file,point,index) end
end

local function label(bb,x,y,w,h,text,point,bold,align,wrapPoint,line,previewFont)
    local value=tostring(text or ""):gsub("[\r\n\t]+"," ")
    local face=previewFont and previewFace(previewFont,point)
    local widget=Text:new{text=value,face=face or Font:getFace("cfont",point),
        padding=0,bold=bold or false,max_width=w}
    if wrapPoint and widget:isTruncated() then
        widget:free()
        widget=Box:new{text=value,face=Font:getFace("cfont",wrapPoint),bold=bold,
            padding=0,width=w,height=h,height_adjust=true,
            height_overflow_show_ellipsis=true,line_height=0.25}
    end
    local dim=widget:getSize()
    local dx=align=="center" and (w-dim.w)/2 or 0
    local top=floor(y+(h-dim.h)/2)
    if line then
        -- The first label sets the baseline for the rest of the line.
        local ascent=widget:getBaseline()
        line.baseline=line.baseline or top+ascent
        top=line.baseline-ascent
    end
    widget:paintTo(bb,floor(x+dx),top)
    widget:free()
    return top+dim.h
end

local function track(bb,x,y,w,state)
    local height=math.max(2,scale(3))
    bb:paintRect(x,y,w,height,BB.COLOR_GRAY)
    local fraction=state.complete and 1 or 0
    if state.total and state.total>0 then fraction=math.min(1,state.completed/state.total) end
    -- Unknown lengths have a fixed leading marker, never an animation.
    bb:paintRect(x,y,math.max(scale(6),floor(w*fraction)),height,BB.COLOR_BLACK)
end

-- This is a ReaderView paint module, not an input widget. Use spare page
-- margin for the label, falling back to an edge line on tight layouts.
local function readerRect(view)
    local w,h=Screen:getWidth(),Screen:getHeight()
    local height=scale(15)
    local doc=view.document
    if view.view_mode=="page" and doc and doc.getPageMargins then
        local margins=doc:getPageMargins()
        local footer=view.footer_visible and view.footer:getHeight() or 0
        if margins.bottom-footer>=height then
            return Geom:new{x=0,y=h-footer-height,w=w,h=height}
        elseif margins.top>=height then
            return Geom:new{x=0,y=0,w=w,h=height}
        end
    end
    return Geom:new{x=0,y=0,w=w,h=math.max(2,scale(3))}
end

function Panel.readerBar(host)
    local view=host.ui.view
    if not view or not view.registerViewModule then return end
    local bar={host=host}
    function bar:paintTo(bb,x,y)
        local state=self.host.transfer or self.host.transferResult
        if not state then return end
        local r=readerRect(self.view)
        if r.h>scale(4) then
            local pad=scale(22)
            local length=floor(r.w*0.25)
            track(bb,x+pad,y+r.y+floor((r.h-scale(3))/2),length,state)
            label(bb,x+pad*2+length,y+r.y,r.w-pad*3-length,r.h,"Kowise: "..state.text,10,true)
        else
            track(bb,x,y+r.y,r.w,state)
        end
    end
    function bar:refresh()
        if self.host.ui.document and not self.host.browser then
            UIManager:setDirty(self.view.dialog or self.host.ui,"ui",readerRect(self.view))
        end
    end
    view:registerViewModule("kowise_transfer",bar)
    return bar
end

local function drawCover(bb,file,x,y,w,h)
    local image=Image:new{file=file,width=w,height=h,scale_factor=0,alpha=true}
    image:paintTo(bb,x,y)
    image:free()
end

-- Reserve leading columns once per page, including rows with no image or checkbox.
local function rowColumns(rows,w,rh,compact,factor)
    local checkWidth,coverWidth=0,0
    for _,r in ipairs(rows) do
        if r.checked~=nil then checkWidth=scale(26*factor) end
        if r.cover and not compact then coverWidth=floor(math.min(w*0.13,rh*0.6)) end
    end
    return checkWidth,coverWidth
end

function Panel:paintTo(bb,x,y)
    local w,h=self.dimen.w,self.contentH
    local m=self.model
    local pad=scale(16)
    -- The library close button occupies the last 11% of the header.
    local side=floor(w*0.11+0.5)
    local thin=math.max(1,scale(0.65))
    local heavy=scale(2)
    self.zones={}
    local function hit(left,top,width,height,tap,hold)
        self.zones[#self.zones+1]={x=left,y=top,w=width,h=height,tap=tap,hold=hold}
    end
    local function line(top,strong)
        bb:paintRect(x,top,w,strong and heavy or thin,strong and BB.COLOR_BLACK or BB.COLOR_GRAY)
    end
    local function bar(buttons,top,height,points)
        local at=x
        local fraction=0
        local header=buttons==m.header and {}
        for i,b in ipairs(buttons) do
            -- Round column boundaries so adjacent cells share the same pixel.
            fraction=fraction+(b.width or 1/#buttons)
            if i==#buttons and not b.width then fraction=1 end
            local width=x+floor(w*fraction+0.5)-at
            -- Align the icons without shrinking their tap targets.
            local left,span=at,width
            if b.right then
                left,span=x+w-side,side
            elseif buttons==m.footer and i==1 then
                span=side
            end
            if b.text then
                label(bb,left+thin,top,span-2*thin,height,b.text,b.font or points,b.active or b.bold,
                    "center",nil,b.text~="×" and header)
                if b.active then bb:paintRect(at+pad,top+height-scale(4),width-2*pad,scale(4),BB.COLOR_BLACK) end
                hit(at,top,width,height,b.tap,b.hold)
            end
            at=at+width
        end
    end
    bb:paintRect(x,y,w,h,BB.COLOR_WHITE)
    bar(m.header,y,self.head,18)
    line(y+self.head,true)
    if m.tabs then
        bar(m.tabs,y+self.head,self.tabs,18)
        line(y+self.head+self.tabs)
        local top=y+self.head+self.tabs
        if self[1] then self[1]:paintTo(bb,x+pad,top+scale(6)) end
        if m.tools then
            bar(m.tools,top,self.tools,16)
            top=top+self.tools
        end
        if m.resume then
            line(top)
            bar(m.resume,top,self.resumeH,17)
        end
        line(y+self.start,true)
    end
    if #m.rows==0 then
        local middle=y+self.start+floor((h-self.start-self.foot-self.transferH)/2)
        label(bb,x+pad,middle-scale(50),w-2*pad,scale(43),m.empty or "No matches",22,true,"center")
        label(bb,x+pad,middle,w-2*pad,scale(40),m.hint or "Back to library",16,false,"center")
        hit(x,y+self.start,w,h-self.start-self.foot-self.transferH,m.emptyTap)
    end
    local f=self.factor
    local checkWidth,cw=rowColumns(m.rows,w,self.rowh,self.compact,f)
    local coverLeft=x+pad+checkWidth
    local left=coverLeft+(cw>0 and cw+pad or 0)
    local width=w-(left-x)-side
    for i,r in ipairs(m.rows) do
        local top=y+self.start+(i-1)*self.rowh
        local rh=self.rowh
        if cw>0 and r.cover then
            local ch=floor(cw*1.22)
            pcall(drawCover,bb,r.cover,coverLeft,top+floor((rh-ch)/2),cw,ch)
        end
        local titleLine=r.checked~=nil and {}
        local room=r.article and not self.compact
        local meta=scale((room and 21 or 24)*f)
        local inset=scale(room and 4 or 5)
        local rest=r.sub and (room and 2 or 1)*meta or 0
        local available=rh-rest-2*inset
        local titleBottom=label(bb,left,top+inset,width,available,r.title,
            floor((room and 21 or 18)*f),not r.previewFont,nil,room and floor(18*f),titleLine,r.previewFont)
        if titleLine then
            label(bb,x+pad,top,checkWidth,rh,r.checked and "☑" or "☐",floor(18*f),true,nil,nil,titleLine)
        end
        -- Center the article as a block, using only the lines the title needed.
        local subTop=r.article and titleBottom or top+rh-rest-inset
        if r.sub then label(bb,left,subTop,width,meta,r.sub,floor(15*f)) end
        local lastLine=room and subTop+meta or subTop
        if room then
            label(bb,left,lastLine,width,meta,r.tags,floor(14*f),true)
        end
        if r.checked==nil then
            label(bb,x+w-side,top,side,rh,r.article and "•••" or "›",18,true,"center")
        end
        if r.percent then
            local progressTop=self.compact and top+rh-meta-inset or lastLine
            label(bb,x+w-side,progressTop,side,meta,r.percent,13,false,"center")
        end
        if r.more then
            hit(x+w-side,top,side,rh,r.more,r.more)
            hit(x,top,w-side,rh,r.tap,r.more)
        else hit(x,top,w,rh,r.tap,r.hold) end
        -- A full page ends at the screen edge or the next bar.
        if i<self.capacity then line(top+rh) end
    end
    local state=self.host.transfer or self.host.transferResult
    if state and self.transferH>0 then
        local top=y+h-self.foot-self.transferH
        local control=math.max(side,scale(96))
        track(bb,x,top,w,state)
        label(bb,x+pad,top+heavy,w-control-2*pad,self.transferH-heavy,state.text,15,true)
        label(bb,x+w-side,top+heavy,side,self.transferH-heavy,state.budgetReached and "Budget" or state.resumable and "Resume" or state.finished and "Dismiss" or "Pause",15,true,"center")
        hit(x+w-control,top,control,self.transferH,function()
            if state.budgetReached then self:push("downloadSettings")
            elseif state.resumable then self.host:resumeTransfer()
            elseif state.finished then self.host:dismissTransfer() else self.host:pauseTransfer() end
        end)
        hit(x,top,w-control,self.transferH,function()
            if self.mode~="sync" then self:push("sync") end
        end)
    end
    if m.footer then
        line(y+h-self.foot,true)
        bar(m.footer,y+h-self.foot,self.foot,16)
    end
end

return Panel
