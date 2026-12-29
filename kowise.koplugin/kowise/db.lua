local SQL = require("lua-ljsqlite3/init")
local migrations = require("kowise/migrations")
local DB = {}
DB.__index = DB

local function schemaVersion(conn)
    local version = tonumber(conn:rowexec("PRAGMA user_version"))
    if version < 0 or version > migrations.current then
        error(("Unsupported Kowise schema %d (latest supported %d)"):format(version, migrations.current))
    end
    return version
end

local function initialize(self)
    local conn = self.conn
    conn:set_busy_timeout(1500)
    conn:exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL")
    local version = schemaVersion(conn)
    if self.path ~= ":memory:" and not self.initialized then
        local mode = self.wal and conn:rowexec("PRAGMA journal_mode=WAL")
        if mode ~= "wal" then conn:rowexec("PRAGMA journal_mode=TRUNCATE") end
    end
    if version == migrations.current then return end

    self:transaction(function()
        -- Another connection could have upgraded the catalog while we waited for the lock.
        local installed = schemaVersion(conn)
        for nextVersion = installed + 1, migrations.current do
            conn:exec(migrations[nextVersion])
        end
        conn:exec("PRAGMA user_version=" .. migrations.current)
    end)
end

function DB:connection()
    if self.conn then return self.conn end
    self.conn = SQL.open(self.path)
    local ok, err = pcall(initialize, self)
    if not ok then
        self:close()
        error(err)
    end
    self.initialized = true
    return self.conn
end

function DB.open(path, wal)
    local self = setmetatable({path=path, wal=wal}, DB)
    self:connection()
    return self
end

function DB:close()
    if self.conn then self.conn:close() self.conn=nil end
end

local function collect(stmt,...)
    stmt:bind(...)
    local header, rows = {}, {}
    while true do
        local row = stmt:step(nil, header)
        if not row then return rows end
        local result = {}
        for i,k in ipairs(header) do
            local value=row[i]
            if type(value)=="cdata" then value=tonumber(value) end
            result[k]=value
        end
        rows[#rows+1]=result
    end
end

function DB:query(sql,...)
    local stmt=self:connection():prepare(sql)
    local ok,rows=pcall(collect,stmt,...)
    local closed,err=pcall(stmt.close,stmt)
    if not ok then error(rows) end
    if not closed then error(err) end
    return rows
end

function DB:one(...)
    return self:query(...)[1]
end

function DB:transaction(fn)
    local db=self:connection()
    db:exec("BEGIN IMMEDIATE")
    local ok,result=pcall(function()
        local value=fn()
        db:exec("COMMIT")
        return value
    end)
    if not ok then
        pcall(db.exec,db,"ROLLBACK")
        error(result)
    end
    return result
end

return DB
