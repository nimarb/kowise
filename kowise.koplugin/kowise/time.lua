-- Pure Gregorian conversion. Reader timestamps are UTC unless they carry an offset.
local Time={}
local floor=math.floor
function Time.parse(value)
    if type(value)~="string" then return end
    local y,m,d,rest=value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
    if not y then return end
    y,m,d=tonumber(y),tonumber(m),tonumber(d)
    local leap=y%4==0 and (y%100~=0 or y%400==0)
    local days={31,leap and 29 or 28,31,30,31,30,31,31,30,31,30,31}
    if not days[m] or d<1 or d>days[m] then return end
    local seconds=0
    if rest~="" then
        local h,mi,s,f,z=rest:match("^[T ](%d%d):(%d%d):(%d%d)(%.?%d*)(.*)$")
        if not h or tonumber(h)>23 or tonumber(mi)>59 or tonumber(s)>59 or f~="" and not f:match("^%.%d+$") then return end
        seconds=h*3600+mi*60+tonumber(s..f)
        if z~="" and z~="Z" then
            local sign,oh,om=z:match("^([+-])(%d%d):?(%d%d)$")
            if not sign or tonumber(oh)>23 or tonumber(om)>59 then return end
            seconds=seconds-(sign=="+" and 1 or -1)*(oh*3600+om*60)
        end
    end
    if m<3 then y=y-1 m=m+12 end
    return (365*y+floor(y/4)-floor(y/100)+floor(y/400)+floor((153*(m-3)+2)/5)+d-719469)*86400+seconds
end

function Time.age(t)
    if not t then return "unknown" end
    local delta=os.time()-t
    if delta<0 or delta>30*86400 then return os.date("%d %b %Y",floor(t)) end
    if delta<60 then return "now" end
    if delta<3600 then return floor(delta/60).."m ago" end
    if delta<86400 then return floor(delta/3600).."h ago" end
    return floor(delta/86400).."d ago"
end
return Time
