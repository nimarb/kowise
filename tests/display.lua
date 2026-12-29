-- Real KOReader widget hierarchy, event routing and geometry. Stand-ins for
-- the e-ink surface and text/image rendering on non-Kindle hosts.
local D={w=1264,h=1680,items={}}
package.path=os.getenv("KOREADER_ROOT").."/frontend/?.lua;"..package.path
table.pack=table.pack or function(...) return {n=select("#",...),...} end
package.loaded.gettext=function(s)return s end
package.loaded.dbg={guard=function()end}
package.loaded["ui/time"]={}
package.loaded["ui/bidi"]={flipDirectionIfMirroredUILayout=function(d)return d end}
package.loaded["ffi/blitbuffer"]={COLOR_BLACK="black",COLOR_WHITE="white",COLOR_GRAY="gray",COLOR_DARK_GRAY="gray"}
local framebuffer=require("ffi/framebuffer")
package.loaded.device={
    screen={getWidth=function()return D.w end,getHeight=function()return D.h end,
        scaleBySize=framebuffer.scaleBySize},
    hasKeys=function() return false end, isTouchDevice=function() return true end,
    canUseWAL=function() return true end,
}
package.loaded["ui/uimanager"]={
    setDirty=function()end,show=function(_,w)D.shown=w end,
    close=function(_,w)if w.onCloseWidget then w:onCloseWidget()end end,
    nextTick=function(_,fn) fn() end,
    scheduleIn=function(_,_,fn)D.later=fn end,
}
package.loaded["ui/font"]={getFace=function(_,font,point,index)
    return {size=package.loaded.device.screen:scaleBySize(point),name=font,index=index}
end}
local text={}
function text:new(o)
    function o:getBaseline()
        return math.ceil(self.face.size*1.05)
    end
    function o:isTruncated()
        return #self.text*self.face.size*0.52>self.max_width
    end
    function o:getSize()
        local width=self.max_width or self.width or 5000
        local textWidth=#self.text*self.face.size*0.52
        local line=math.ceil(self.face.size*1.35)
        local height=self.height or line
        if self.height_adjust then
            line=math.floor(self.face.size*(1+self.line_height)+0.5)
            local lines=math.min(math.ceil(textWidth/width),math.max(1,math.floor(height/line)))
            height=lines*line
        end
        return {w=math.min(width,textWidth),h=height}
    end
    function o:paintTo(_,x,y)
        local box=self:getSize()
        assert(x>=0 and y>=0 and x+box.w<=D.w+1 and y+box.h<=D.h+1,self.text)
        table.insert(D.items,{text=self.text,x=x,y=y,w=box.w,h=box.h,fontSize=self.face.size,
            font=self.face.name,faceIndex=self.face.index,bold=self.bold,
            baseline=y+self:getBaseline()})
    end
    function o:free()end
    return o
end
package.loaded["ui/widget/textwidget"]=text
package.loaded["ui/widget/textboxwidget"]=text
package.loaded["ui/widget/imagewidget"]={}
package.loaded["ui/widget/inputtext"]={new=function(_,o)
    function o:getText()return self.text end
    function o:getKeyboardDimen()return {h=240} end
    function o:onShowKeyboard()end
    function o:handleEvent()end
    function o:onCloseKeyboard()end
    function o:onCloseWidget()end
    return text:new(o)
end}
function D.type(w,value)
    local field=assert(w[1])
    field.text=value
    field.edit_callback()
    D.paint(w)
end
function D.paint(w)
    D.items={}
    D.lines={}
    w:paintTo({paintRect=function(_,x,y,width,height,color)
        if width==D.w and color~="white" then D.lines[#D.lines+1]=y end
    end},0,0)
end
function D.find(label)
    for _,row in ipairs(D.items) do
        if row.text==label then return row end
    end
    error("missing "..label)
end
function D.tap(w,label,action)
    local box=D.find(label)
    local pos=require("ui/geometry"):new{x=box.x+box.w/2,y=box.y+box.h/2,w=0,h=0}
    assert(w:onGesture({ges=action or "tap",pos=pos}))
    D.paint(w)
end
function D.checked(label)
    local title=D.find(label)
    for _,box in ipairs(D.items) do
        if box.baseline==title.baseline and (box.text=="☑" or box.text=="☐") then
            assert(box.x+box.w<=title.x)
            return box.text=="☑"
        end
    end
    error("missing checkbox for "..label)
end
function D.tapCheckbox(w,label,checked)
    assert(D.checked(label)==checked,label)
    D.tap(w,label)
end
return D
