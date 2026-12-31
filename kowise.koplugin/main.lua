-- KOReader assigns plugin.path only after running this file.
local root=assert(debug.getinfo(1,"S").source:match("^@(.+)/main%.lua$"))
local Boot=dofile(root.."/bootstrap.lua")
local version=dofile(root.."/_meta.lua").version
local ok,updates,start=pcall(Boot.open,root,version)
if ok then return updates:launch(start) end

-- An unknown installation must not open the library with older code.
local Recovery=require("ui/widget/container/widgetcontainer"):extend{is_doc_only=false}
function Recovery:init()
    self.ui:registerPostInitCallback(function()
        local InfoMessage=require("ui/widget/infomessage")
        require("ui/uimanager"):show(InfoMessage:new{
            text="Cannot verify KOWise. Reinstall from the official ZIP.",
        })
    end)
end
return Recovery
