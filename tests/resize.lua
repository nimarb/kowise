-- Optional native check. Run from a desktop KOReader distribution with
-- its shared libraries on the loader path. Arguments: repo and scratch dir.
local root,tmp=unpack(arg)
package.path=root.."/kowise.koplugin/?.lua;"..package.path
local ffi=require("ffi")
ffi.log=function()end
require("ffi/loadlib")
local BB=require("ffi/blitbuffer")
local Media=require("kowise/media")
local jpeg=require("ffi/jpeg")
ffi.cdef[[
size_t WebPEncodeLosslessRGBA(const uint8_t *, int, int, int, uint8_t **);
void WebPFree(void *);
]]

local function fixture(ext,w,h)
    local src=BB.new(w,h,BB.TYPE_BBRGB32)
    -- Right half transparent for PNG/WebP, white for JPEG.
    if ext=="jpg" then src:fill(BB.COLOR_WHITE) end
    src:paintRect(0,0,w/2,h,BB.COLOR_BLACK)
    local data
    if ext=="webp" then
        local webp=ffi.loadlib("webp","7")
        local out=ffi.new("uint8_t*[1]")
        local n=webp.WebPEncodeLosslessRGBA(ffi.cast("uint8_t*",src.data),w,h,src.stride,out)
        assert(n>0)
        data=ffi.string(out[0],n)
        webp.WebPFree(out[0])
    else
        local path=tmp.."/fixture."..ext
        if ext=="jpg" then src:writeJPG(path) else src:writePNG(path) end
        local f=assert(io.open(path,"rb"))
        data=f:read("*a")
        f:close()
        assert(os.remove(path))
    end
    src:free()
    return data
end

local function check(ext,w,h,cover,tw,th)
    local input=fixture(ext,w,h)
    local media=Media.new(function() return {code=200,body=input} end,6*1024*1024)
    local output,suffix=media:fetch("https://example.invalid/picture",cover)
    assert(suffix=="jpg" and output,ext.." conversion")
    local image,x,y=jpeg.openDocumentFromMem(output,false)
    assert(x==tw and y==th)
    assert(image:getPixel(10,10):getColor8().a<10,"black content")
    assert(image:getPixel(x-10,10):getColor8().a>245,"white background")
    image:free()
    print(ext,w,h,"->",x,y,"ok")
end
check("jpg",2400,1260,true,320,168)
check("png",1024,768,true,320,240)
check("webp",1200,630,true,320,168)
check("webp",2560,3111,false,1264,1536)
