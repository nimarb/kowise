local Transport=require("kowise/transport")
local Runner={}

-- Persist reservations before giving control to KOReader. Cancellation may
-- consume one slot, since the server could have already seen the request.
local function reserve(c,write,now)
    local limit=write and 50 or 20
    local key=write and "write_times" or "read_times"
    local slots={}
    for _,t in ipairs(c:state(key) or {}) do
        if t>now-61 then slots[#slots+1]=t end
    end
    local start=now
    if #slots>=limit then start=table.remove(slots,1)+61 end
    if start-now>61 then return end
    slots[#slots+1]=start
    c:saveState(key,slots)
    return start-now
end

function Runner.interruption(r)
    if r.status then return r.status end
    if not r.code or r.permanent or r.oversize then return end
    if r.code==429 then return "rate_limited" end
    if r.code==0 or r.code==408 or r.code>=500 then return "interrupted" end
end

function Runner.new(c,worker,clock)
    clock=clock or os.time
    local function request(q,retrying)
        local wait=0
        local api=q.op~="image" and q.op~="raw"
        local write=q.op=="patch" or q.op=="highlight" or q.op=="save_link"
        if api then
            local now=clock()
            local delay=math.max(0,(c:state("cooldown") or 0)-now)
            if delay>0 and not retrying then return {code=429,unstarted=true,reason="Retry in "..delay.." seconds"} end
            wait=reserve(c,write,now+delay)
            if not wait then return {code=429,unstarted=true,reason="Check device clock or resume in a minute"} end
            wait=wait+delay
        end
        c:close()
        local result=worker(q,wait)
        if not result then return {code=0,status="paused",reason="Paused",unstarted=wait>0 and not q.dispatched} end
        if api and result.code==429 then
            local retry=math.max(1,math.ceil(result.retry or 60+math.random(10)))
            c:saveState("cooldown",clock()+retry)
            -- One cancellable wait for a throttled read. Never replay a write.
            if not write and not retrying and retry<=120 then return request(q,true) end
            result.reason="Reader rate limit. Retry in "..retry.." seconds."
        end
        return Transport.decode(q,result)
    end
    return request
end

-- Small local batches only need to return control to the event loop.
-- The old scheduled callback cannot resume a later operation.
function Runner.yield(job,active)
    local co=coroutine.running()
    if not co or not active() then return active() end
    local signal={}
    local function resume()
        if job.signal~=signal then return end
        job.signal=nil
        if coroutine.running()~=co then coroutine.resume(co) end
    end
    signal.dismiss_callback=resume
    job.signal=signal
    require("ui/uimanager"):nextTick(resume)
    if job.signal==signal then coroutine.yield() end
    return active()
end

-- A table gives Trapper a dismissal callback without installing a modal
-- TrapWidget. The job owns the callback for just one outstanding worker.
function Runner.task(job,active,q,task,delay)
    if not active() then return end
    local signal={}
    job:report(q,delay)
    job.catalog:close()
    job.signal=signal
    local done,result=require("ui/trapper"):dismissableRunInSubprocess(task,signal)
    job.signal=nil
    if done and active() then return result end
end

function Runner.worker(token,active,job,fetch)
    fetch=fetch or Transport.fetch
    return function(q,delay)
        if delay>0 and not Runner.task(job,active,q,function()
            require("socket").sleep(delay)
            return true
        end,delay) then return end
        if not active() then return end
        if q.stillValid and not q.stillValid() then return {code=0,unstarted=true,reason="Changed locally"} end
        q.dispatched=true
        local result=Runner.task(job,active,q,function()return fetch(q,token)end)
        if not active() then return end
        return result or {code=0,reason="Network worker stopped"}
    end
end

return Runner
