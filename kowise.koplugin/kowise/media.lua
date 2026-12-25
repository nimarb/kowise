-- Image header guards from Endle/readwisereader.koplugin (AGPL-3.0).
-- Kowise adds a per-item budget, passive embedding and bounded cover selection.
-- URLs and Content-Type headers may not describe the actual image format.
local function imageSuffix(data)
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if data:sub(1, 3) == "\255\216\255" then return "jpg" end
    if data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a" then return "gif" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "webp" end
end

-- Unsigned integer of `count` bytes at `pos`, or nil past the end of data.
local function uint(data, pos, count, little_endian)
    if #data < pos + count - 1 then return nil end
    local value = 0
    for k = 0, count - 1 do
        value = value * 256 + data:byte(little_endian and pos + count - 1 - k or pos + k)
    end
    return value
end

local function jpegSize(data)
    local pos = 3 -- after the start-of-image marker
    while pos + 3 <= #data do
        if data:byte(pos) ~= 0xFF then return nil end
        local marker = data:byte(pos + 1)
        if marker == 0xFF then
            pos = pos + 1 -- fill byte
        elseif marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8) then
            pos = pos + 2 -- markers without a length
        elseif marker == 0xD9 or marker == 0xDA then
            return nil -- end of image or image data before any frame header
        elseif marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
            -- start of frame: length, precision, height, width
            return uint(data, pos + 7, 2), uint(data, pos + 5, 2)
        else
            local length = uint(data, pos + 2, 2)
            if not length then return nil end
            pos = pos + 2 + length
        end
    end
end

-- Width and height from the image header, without decoding the image.
local function imageSize(data, suffix)
    if suffix == "png" then
        if data:sub(13, 16) ~= "IHDR" then return nil end
        return uint(data, 17, 4), uint(data, 21, 4)
    elseif suffix == "gif" then
        return uint(data, 7, 2, true), uint(data, 9, 2, true)
    elseif suffix == "jpg" then
        return jpegSize(data)
    end
    local chunk = data:sub(13, 16)
    if chunk == "VP8X" then
        local width, height = uint(data, 25, 3, true), uint(data, 28, 3, true)
        return width and width + 1, height and height + 1
    elseif chunk == "VP8 " then
        if data:sub(24, 26) ~= "\157\1\42" then return nil end
        local width, height = uint(data, 27, 2, true), uint(data, 29, 2, true)
        return width and width % 16384, height and height % 16384
    elseif chunk == "VP8L" then
        local bits = data:byte(21) == 0x2F and uint(data, 22, 4, true)
        if not bits then return nil end
        return bits % 16384 + 1, math.floor(bits / 16384) % 16384 + 1
    end
end
local function prepare(data,cover,cap)
    if type(data)~="string" or #data>cap then return end
    local ext=imageSuffix(data)
    if not ext then return end
    local w,h=imageSize(data,ext)
    if not w or not h or w<16 or h<16 or w>8192 or h>8192 or w*h>8388608 then return end
    if w*h<=(cover and 700000 or 3000000) then return data,ext end
    -- Bound input before invoking a decoder. GIF frame count is unbounded.
    if ext=="gif" then return end
    local scale=math.min((cover and 320 or 1264)/w,(cover and 320 or 1680)/h)
    local tw,th=math.floor(w*scale+.5),math.floor(h*scale+.5)
    if tw<16 or th<16 then return end
    local ok,jpeg=pcall(function()
        return require("kowise/resize")(data,ext,w,h,tw,th,cap)
    end)
    if ok and type(jpeg)=="string" and #jpeg>0 and #jpeg<=cap then return jpeg,"jpg" end
end

local Media={}
Media.__index=Media
function Media.new(request,budget)
    return setmetatable({request=request,budget=budget,remaining=18},Media)
end
function Media:fetch(url,cover,maxBytes,process)
    local cap=math.min(self.budget,maxBytes or self.budget)
    if type(url)~="string" or not url:match("^https://") or self.paused
        or self.remaining<=0 or cap<=0 then return end
    self.remaining=self.remaining-1
    local label=cover and "Saving cover" or "Saving article image"
    local function load(fetch)
        local r=fetch({op="image",url=url,cap=cap,label=label})
        local used=type(r.body)=="string" and #r.body or r.bytes or 0
        local data,suffix
        if r.code==200 then data,suffix=prepare(r.body,cover,cap) end
        -- Count the larger of transferred and stored bytes for each image.
        return {data=data,suffix=suffix,used=math.max(used,data and #data or 0),paused=r.reason=="Paused"}
    end
    -- Inline images already run inside the article worker. Covers get their
    -- own worker so the UI never decodes a full-resolution download.
    local result
    if process then result=process(label,load) else result=load(self.request) end
    if not result or result.paused then self.paused=true return end
    self.budget=self.budget-result.used
    return result.data,result.suffix
end
function Media:embed(url,available)
    -- Base64 uses four bytes for every three input bytes, rounded up.
    local limit=math.floor((available-#"data:image/jpeg;base64,")/4)*3
    local data,ext=self:fetch(url,false,limit)
    if data then
        local encoded=require("mime").b64(data)
        return "data:image/"..(ext=="jpg" and "jpeg" or ext)..";base64,"..encoded
    end
end
return Media
