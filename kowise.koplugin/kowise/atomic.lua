-- Create with mode 0600 where supported. The caller handles directory sync.
return function(path,body)
    local ffi=require("ffi")
    require("ffi/posix_h")
    local util=require("ffi/util")
    local name=path..".tmp.XXXXXX"
    local tmp=ffi.new("char[?]",#name+1,name)
    local fd=ffi.C.mkstemps(tmp,0)
    assert(fd>=0)
    local ok=ffi.C.write(fd,body,#body)==#body and util.fsyncOpenedFile(fd,true)
    local file=ffi.string(tmp)
    if ffi.C.close(fd)~=0 or not ok or not os.rename(file,path) then
        os.remove(file)
        error("Could not save file")
    end
end
