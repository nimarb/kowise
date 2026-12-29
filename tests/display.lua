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
    setDirty=function()end,show=function()end,
    close=function(_,w)if w.onCloseWidget then w:onCloseWidget()end end,
    nextTick=function(_,fn) fn() end,
    scheduleIn=function(self,_,fn)self.later=fn end,
}
package.loaded["ui/font"]={getFace=function(_,_,point)
    return {size=package.loaded.device.screen:scaleBySize(point)}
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
        return {w=math.min(width,textWidth),h=self.height or math.ceil(self.face.size*1.35)}
    end
    function o:paintTo(_,x,y)
        local box=self:getSize()
        D.items[self.text]=require("ui/geometry"):new{x=x+box.w/2,y=y+box.h/2,w=0,h=0}
    end
    function o:free()end
    return o
end
package.loaded["ui/widget/textwidget"]=text
package.loaded["ui/widget/textboxwidget"]=text
package.loaded["ui/widget/imagewidget"]={}

function D.paint(w)
    D.items={}
    w:paintTo({paintRect=function()end},0,0)
end
function D.find(label)
    return assert(D.items[label],"missing "..label)
end
function D.tap(w,label,action)
    assert(w:onGesture({ges=action or "tap",pos=D.find(label)}))
end
return D
