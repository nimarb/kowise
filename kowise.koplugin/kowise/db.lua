local SQL = require("lua-ljsqlite3/init")
local DB = {}
DB.__index = DB

local schema = [[
CREATE TABLE device_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE documents (
    id TEXT PRIMARY KEY, remote TEXT NOT NULL, updated REAL, title TEXT NOT NULL DEFAULT 'Untitled',
    author TEXT, site TEXT, category TEXT, location TEXT, tags TEXT, notes TEXT,
    saved REAL, moved REAL, published REAL, opened REAL, minutes REAL, progress REAL,
    last_local REAL, local_progress REAL
);
CREATE INDEX moved_idx ON documents(location,moved DESC,id);
CREATE INDEX saved_idx ON documents(location,saved DESC,id);
CREATE INDEX last_read ON documents(last_local DESC,id)
    WHERE local_progress>0 AND local_progress<1 AND location!='archive';
CREATE INDEX all_moved ON documents(moved DESC,id);
CREATE TABLE labels (document TEXT, name TEXT, PRIMARY KEY(document,name));
CREATE INDEX label_idx ON labels(name,document);
CREATE TABLE trip (id TEXT PRIMARY KEY);
-- A refresh builds the other slot so a paused sync never empties the library.
CREATE TABLE library_window (
    slot INTEGER NOT NULL, position INTEGER NOT NULL, id TEXT NOT NULL,
    PRIMARY KEY(slot,position), UNIQUE(slot,id)
);
CREATE TABLE batches (slot INTEGER PRIMARY KEY, snapshot TEXT NOT NULL);
CREATE TABLE files (
    id TEXT PRIMARY KEY, path TEXT UNIQUE, bytes INTEGER, kind TEXT,
    state TEXT NOT NULL, reason TEXT, pinned INTEGER DEFAULT 0, priority INTEGER DEFAULT 0,
    staging TEXT, target TEXT, digest TEXT, media INTEGER, text_row INTEGER, opened INTEGER DEFAULT 0,
    cover TEXT UNIQUE, cover_bytes INTEGER, cover_digest TEXT
);
CREATE INDEX explicit_files ON files(id) WHERE pinned=1 OR priority>0;
CREATE TABLE changes (
    id TEXT, field TEXT, base TEXT, wanted TEXT NOT NULL, state TEXT NOT NULL,
    observed TEXT, sent TEXT, reason TEXT, at REAL, PRIMARY KEY(id,field)
);
CREATE INDEX edit_order ON changes(state,at,id,field);
CREATE TABLE notebook (
    key TEXT PRIMARY KEY, parent TEXT NOT NULL, passage TEXT, note TEXT,
    external_id TEXT, status TEXT, sent_note TEXT, changed REAL, has_anchor INTEGER DEFAULT 0
);
CREATE INDEX pending_marks ON notebook(status,changed,key);
CREATE INDEX external_marks ON notebook(external_id);
CREATE INDEX parent_idx ON notebook(parent);
CREATE TABLE child_notes (id TEXT PRIMARY KEY, parent TEXT NOT NULL, content TEXT NOT NULL);
CREATE INDEX child_notes_parent ON child_notes(parent);
CREATE TABLE reader_tags (name TEXT PRIMARY KEY, seen INTEGER NOT NULL);
PRAGMA user_version=1;
]]

function DB:connection()
    if not self.conn then
        local conn = SQL.open(self.path)
        self.conn = conn
        conn:set_busy_timeout(1500)
        conn:exec("PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL")
        local v = tonumber(conn:rowexec("PRAGMA user_version"))
        if v~=0 and v~=1 then self:close() error("Incompatible Kowise database") end
        if self.path ~= ":memory:" and not self.initialized then
            local mode = self.wal and conn:rowexec("PRAGMA journal_mode=WAL")
            if mode ~= "wal" then conn:rowexec("PRAGMA journal_mode=TRUNCATE") end
        end
        if v == 0 then
            self:transaction(function() conn:exec(schema) end)
        end
        self.initialized = true
    end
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
