-- Files owns all writes. Share predicates between the catalog queries,
-- queue, list and swipe actions so only explicit requests restore a copy.
local State={}
State.automatic="coalesce(f.state,'idle') IN ('idle','queued','fetching')"
State.problem="f.state IN ('missing','failed','attention')"
State.requestable="('idle','missing','queued','failed','fetching','removed')"
local names={attention="Needs attention",removed="Removed locally",failed="Failed",
    missing="Missing",queued="Queued",fetching="Paused",staged="Staged",removing="Removing"}
function State.canOpen(d)
    return d.state=="ready" or d.state=="attention"
end
function State.canQueue(d)
    return d and not State.canOpen(d)
        and d.state~="staged" and d.state~="removing"
end
function State.label(d,transfer)
    if transfer and transfer.item==d.id and d.state~="ready" then return "Downloading" end
    if d.state=="ready" then return (d.media or 0)>0 and "Text only" or "Downloaded" end
    return names[d.state] or "Online only"
end
return State
