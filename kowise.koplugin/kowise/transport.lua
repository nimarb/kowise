local json=require("dkjson")
local Time=require("kowise/time")
local Settings=require("kowise/settings")
local Transport={userAgent="Kowise"}
local base="https://readwise.io/api/v3/"
local function encode(s)
    return (s:gsub("[^%w%-%._~]",function(b) return ("%%%02X"):format(b:byte()) end))
end
local months={Jan=1,Feb=2,Mar=3,Apr=4,May=5,Jun=6,Jul=7,Aug=8,Sep=9,Oct=10,Nov=11,Dec=12}
function Transport.date(date)
    local d,m,y,t=(date or ""):match("(%d+) (%a+) (%d%d%d%d) (%d%d:%d%d:%d%d) GMT")
    if months[m] then return Time.parse(("%s-%02d-%02dT%sZ"):format(y,months[m],d,t)) end
end

function Transport.matches(host,names)
    for _,name in ipairs(names or {}) do
        name=name:lower()
        if name==host or (name:match("^%*%.[%w%.%-]+%.[%w%-]+$") and host:match("^[^.]+%.(.+)$")==name:sub(3)) then
            return true
        end
    end
    return false
end

-- Connect to the checked IPv4 address, never resolve again after filtering.
function Transport.public(ip)
    local a,b,c,d=ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not d then return false end
    a,b,c,d=tonumber(a),tonumber(b),tonumber(c),tonumber(d)
    return a>0 and a<224 and b<256 and c<256 and d<256 and a~=10 and a~=127
        and not (a==169 and b==254) and not (a==172 and b>=16 and b<=31)
        and not (a==192 and (b==168 or b==0 or b==88 and c==99))
        and not (a==100 and b>=64 and b<=127) and not (a==198 and (b==18 or b==19 or b==51 and c==100))
        and not (a==203 and b==0 and c==113)
end
function Transport.prepare(q,token)
    local r={method="GET",headers={["User-Agent"]=Transport.userAgent,["Accept-Encoding"]="identity"}}
    if q.op=="image" or q.op=="raw" or q.op=="update" then
        if type(q.url)~="string" or #q.url>16384 or q.url:find("[%c%s\\#]") then return end
        local host,uri=q.url:match("^https://([%w%.%-]+)(/.*)$")
        if not host or #host>253 or not host:match("%.[%a]+$") or host:sub(1,1)=="."
            or host:find("..",1,true) then return end
        for label in host:gmatch("[^.]+") do
            if #label>63 or label:find("^%-") or label:find("%-$") then return end
        end
        r.url,r.host,r.uri=q.url,host:lower(),uri
        if q.op=="update" then
            if r.host=="github.com" then
                if not uri:match("^/nimarb/kowise/releases/latest/download/kowise%.update$")
                    and not uri:match("^/nimarb/kowise/releases/download/v%d+%.%d+%.%d+/kowise%.update$") then return end
            elseif r.host~="release-assets.githubusercontent.com" then return end
        end
        return r
    end
    if not Settings.validToken(token) then return end
    if q.id and not q.id:match("^[%w_%-]+$") then return end
    r.headers.Authorization="Token "..token
    r.host="readwise.io"
    if q.op=="patch" and q.id then
        r.method,r.url="PATCH",base.."update/"..q.id.."/"
    elseif q.op=="highlight" or q.op=="save_link" then
        r.method,r.url="POST",base.."save/"
    elseif q.op=="tags" then
        r.url=base.."tags/"..(q.cursor and "?pageCursor="..encode(q.cursor) or "")
    elseif q.op=="list" or q.op=="get" or q.op=="body" or q.op=="batch" then
        local size=q.id and 1 or q.page_size or 100
        if type(size)~="number" or size<1 or size>100 or size%1~=0 then return end
        local params={"limit="..size}
        if q.id then params[#params+1]="id="..encode(q.id) end
        if q.after then params[#params+1]="updatedAfter="..encode(q.after) end
        if q.cursor then params[#params+1]="pageCursor="..encode(q.cursor) end
        if q.location then params[#params+1]="location="..encode(q.location) end
        if q.op=="body" or q.op=="batch" then
            params[#params+1]="withHtmlContent=true&withRawSourceUrl=true"
        end
        r.url=base.."list/?"..table.concat(params,"&")
    else return end
    if q.body then
        r.body=json.encode(q.body)
        r.headers["Content-Type"]="application/json"
        r.headers["Content-Length"]=tostring(#r.body)
    end
    return r
end

local function connection(host,ca,allowRead)
    local socket=require("socket")
    local ssl=require("ssl")
    local ip=socket.dns.toip(host)
    assert(ip and Transport.public(ip))
    local tcp=assert(socket.tcp())
    local adapter={}
    function adapter:settimeout() return tcp:settimeout(12) end
    function adapter:close() return tcp:close() end
    function adapter:connect(target,port)
        assert(target:lower()==host and tonumber(port)==443)
        assert(tcp:connect(ip,443))
        tcp=assert(ssl.wrap(tcp,{mode="client",protocol="any",verify="peer",cafile=ca,
            options={"all","no_sslv2","no_sslv3","no_tlsv1","no_tlsv1_1"}}))
        tcp:sni(host)
        tcp:settimeout(15)
        assert(tcp:dohandshake())
        local ext=assert(tcp:getpeercertificate()):extensions()
        local san=ext["2.5.29.17"]
        if not san or not Transport.matches(host,san.dNSName) then tcp:close() error("TLS name mismatch") end
        return 1
    end
    function adapter:receive(pattern,prefix)
        if not allowRead(pattern) then
            tcp:close()
            return nil,"closed"
        end
        return tcp:receive(pattern,prefix)
    end
    for _,method in ipairs({"send","getfd","dirty"}) do
        adapter[method]=function(_,...) return tcp[method](tcp,...) end
    end
    return adapter
end

-- This function runs in Trapper's worker. Return plain data only, no LuaSec
-- objects, secret-bearing request state or untrusted error messages.
function Transport.fetch(q,token,ca)
    local r=Transport.prepare(q,token)
    if not r then return {code=0,permanent=true,reason="Invalid request or unsupported URL"} end
    local http=require("socket.http")
    if http.PROXY then return {code=0,permanent=true,reason="Proxy not supported"} end
    local out
    if q.op=="raw" then
        out=io.open(q.path,"wb")
        if not out then return {code=0,status="storage",reason="Write failed"} end
    end
    local hash=out and require("ffi/sha2").sha256()
    local n,chunks,stopped,start=0,{},nil,os.time()
    local status,oversize
    local cap=q.cap or 6*1024*1024
    -- LuaSocket asks for an entire HTTP chunk before the sink sees any
    -- bytes. Bound that read as well as cumulative writes. Fixed-size
    -- reads may ask for one block even at EOF on close-delimited bodies.
    local function allowRead(pattern)
        if os.time()-start>(out and 180 or 60) then stopped="Timeout"
        elseif type(pattern)=="number" and pattern>math.max(8192,cap-n) then
            stopped,oversize="Response too large",true
        end
        return not stopped
    end
    local function sink(chunk)
        if not chunk then return 1 end
        n=n+#chunk
        if n>cap then stopped,oversize="Response too large",true
        elseif os.time()-start>(out and 180 or 60) then stopped="Timeout"
        elseif out then
            if not out:write(chunk) then stopped,status="Write failed","storage" else hash(chunk) end
        else chunks[#chunks+1]=chunk end
        if stopped then return nil,stopped end
        return 1
    end
    local ok,res,code,headers=pcall(http.request,{
        url=r.url,uri=r.uri,method=r.method,headers=r.headers,redirect=false,
        create=function() return connection(r.host,ca or "data/ca-bundle.crt",allowRead) end,
        source=r.body and require("ltn12").source.string(r.body),sink=sink,
    })
    if out and not out:close() then stopped,status="Write failed","storage" end
    if not ok or not res or stopped then
        return {code=0,reason=stopped or "Connection or TLS failed. Check Wi-Fi and clock.",
            status=status,oversize=oversize,bytes=n}
    end
    headers=headers or {}
    if headers["content-length"] and n~=tonumber(headers["content-length"]) then
        return {code=0,reason="Incomplete transfer",bytes=n}
    end
    if q.op=="update" and code==302 then return {code=code,location=headers.location} end
    if code~=200 and code~=201 and code~=204 then
        return {code=code,bytes=n,retry=tonumber(headers["retry-after"]),
            reason=code==429 and "Rate limited. Resume later." or code==401 and "Check access token" or "HTTP "..tostring(code)}
    end
    return {code=code,body=not out and table.concat(chunks) or nil,bytes=n,digest=hash and hash(),date=Transport.date(headers.date)}
end

-- Only this credential-free request can follow GitHub release redirects.
-- Validate each hop again and never return signed CDN URLs to the UI.
function Transport.update(cap,ca)
    local url="https://github.com/nimarb/kowise/releases/latest/download/kowise.update"
    for _=1,3 do
        local res=Transport.fetch({op="update",url=url,cap=cap},nil,ca)
        if res.code==200 then return res.body end
        if res.code~=302 or not res.location then return nil,res.code end
        url=res.location
    end
end

function Transport.decode(q,r)
    if r.body and q.op~="image" and r.body~="" then
        local value,pos,err=json.decode(r.body,1,json.null)
        if err or type(value)~="table" or value==json.null or r.body:find("%S",pos) then
            return {code=0,reason="Invalid Reader response"}
        end
        r.data=value
        r.body=nil
    end
    return r
end
return Transport
