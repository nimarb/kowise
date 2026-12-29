-- Forward only. Append the next numbered migration and bump current.
-- Fix released migrations with a new migration. Never edit or renumber them.
local migrations = { current = 3 }

-- 1. Initial catalog
migrations[1] = [[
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
]]

-- 2. Independent Library and Feed batches
-- Reset shared previews, sync checkpoints and any paused job. Keep documents and edits.
migrations[2] = [[
DROP TABLE batches;
DELETE FROM library_window;
DELETE FROM device_state WHERE key IN ('last_sync','scan','paused_job');
CREATE TABLE batches (
    slot INTEGER PRIMARY KEY, section TEXT NOT NULL, number INTEGER NOT NULL,
    snapshot TEXT NOT NULL, UNIQUE(section,number)
);
]]

-- 3. Retire the trip list without touching downloaded copies or edits.
migrations[3] = [[
DROP TABLE trip;
DELETE FROM device_state WHERE key IN ('view','paused_job')
    AND (instr(value,'"preset":"trip"') OR instr(value,'"scope":"trip"'));
]]

assert(#migrations == migrations.current, "Update the current schema version in migrations.lua")
return migrations
