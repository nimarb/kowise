-- Loaded only in the download worker, after Media has checked source dimensions.
local ffi=require("ffi")
local BB=require("ffi/blitbuffer")
local mupdf=require("ffi/mupdf")
require("ffi/turbojpeg_h")
local jpeg=ffi.loadlib("turbojpeg","0.5.0","turbojpeg","0.4.0","turbojpeg","0.3.0","turbojpeg")

-- KOReader's animation decoder holds multiple full-size frames. Decode static
-- WebP into one bounded buffer instead, then scale it with KOReader's MuPDF.
ffi.cdef[[
int WebPGetInfo(const uint8_t *, size_t, int *, int *);
uint8_t *WebPDecodeRGBAInto(const uint8_t *, size_t, uint8_t *, size_t, int);
]]
local function webpImage(data,w,h,tw,th)
    local webp=ffi.loadlib("webp","7")
    local width,height=ffi.new("int[1]"),ffi.new("int[1]")
    if webp.WebPGetInfo(data,#data,width,height)==0 or width[0]~=w or height[0]~=h then return end
    local src=BB.new(w,h,BB.TYPE_BBRGB32)
    local pixels=webp.WebPDecodeRGBAInto(data,#data,ffi.cast("uint8_t*",src.data),src.stride*h,src.stride)
    local scaled
    if pixels~=nil then scaled=mupdf.scaleBlitBuffer(src,tw,th) end
    src:free()
    return scaled
end

-- Encode directly to memory. No temporary filenames or half-written images
-- to recover if a transfer is paused or the Kindle goes to sleep.
local function encode(gray,cap)
    local out,size=ffi.new("unsigned char*[1]"),ffi.new("size_t[1]")
    local handle=jpeg.tj3Init(jpeg.TJINIT_COMPRESS)
    if handle==nil then return end
    local ok=jpeg.tj3Set(handle,jpeg.TJPARAM_SUBSAMP,jpeg.TJSAMP_GRAY)==0
        and jpeg.tj3Set(handle,jpeg.TJPARAM_QUALITY,85)==0
        and jpeg.tj3Compress8(handle,ffi.cast("const unsigned char*",gray.data),
            gray.w,gray.stride,gray.h,jpeg.TJPF_GRAY,out,size)==0
    jpeg.tj3Destroy(handle)
    local data
    if ok and size[0]<=cap then data=ffi.string(out[0],size[0]) end
    jpeg.tj3Free(out[0])
    return data
end

return function(data,ext,w,h,tw,th,cap)
    local image
    if ext=="webp" then image=webpImage(data,w,h,tw,th)
    else image=mupdf.renderImage(data,#data,tw,th) end
    if not image then return end
    if image.w~=tw or image.h~=th then image:free() return end
    local gray=BB.new(tw,th,BB.TYPE_BB8)
    local kind=image:getType()
    if kind==BB.TYPE_BB8A or kind==BB.TYPE_BBRGB32 then
        gray:fill(BB.COLOR_WHITE)
        if ext=="webp" then gray:alphablitFrom(image)
        else gray:pmulalphablitFrom(image) end
    else
        gray:blitFrom(image)
    end
    image:free()
    local result=encode(gray,cap)
    gray:free()
    return result
end
