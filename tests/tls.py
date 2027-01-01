"""Exercise the actual LuaSocket/LuaSec transport against a loopback-only TLS peer.

Use KOREADER_ROOT and LUA_CPATH with host-native builds of the KOReader
dependencies. No API credentials, external DNS or system trust changes.
"""
import json
import os
import re
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading

ROOT = Path(os.environ["KOREADER_ROOT"]).resolve()
PLUGIN = Path(__file__).resolve().parents[1] / "kowise.koplugin"
CLIENT = r"""
local base,plugin,port,ca,expected,case=unpack(arg)
package.path=plugin.."/?.lua;"..base.."/common/?.lua;"..base.."/?.lua;"..package.path
-- KOReader builds export score and mcore. Also support stock LuaSocket.
if not pcall(require,"socket.score") then package.loaded["socket.score"]=require("socket.core") end
if not pcall(require,"mime.mcore") then package.loaded["mime.mcore"]=require("mime.core") end
local socket=require("socket")
local test_socket=assert(socket.tcp())
local methods=getmetatable(test_socket).__index
local connect=methods.connect
test_socket:close()
methods.connect=function(self,ip,p)
    assert(ip=="1.2.3.4" and p==443)
    return connect(self,"127.0.0.1",tonumber(port))
end
socket.dns.toip=function(host)
    if case=="update" then
        assert(host=="github.com" or host=="release-assets.githubusercontent.com")
    else
        assert(host=="readwise.io")
    end
    return "1.2.3.4"
end
if case=="update" then
    local transport=require("kowise/transport")
    local boot=dofile(plugin.."/bootstrap.lua")
    assert(transport.update(boot.limit,ca)=="signed\0bytes")
    return
end
if case=="library" or case=="limited" then
    local ffi=require("ffi")
    ffi.cdef("void free(void*);")
    package.loaded["ffi/posix_h"]=true
    ffi.loadlib=function(lib)return ffi.load(lib)end
    local Catalog=require("kowise/catalog")
    local Files=require("kowise/files")
    local Sync=require("kowise/sync")
    local Runner=require("kowise/runner")
    local function request(q)
        return require("kowise/transport").fetch(q,"dummy-test-token",ca)
    end
    local path_db=case..".db"
    local settings=require("kowise/settings").open()
    settings:set("library","locations",{"inbox","later","archive","shortlist"})
    local c=Catalog.open(path_db,true,settings)
    c.config:set("library","preview_limit",case=="limited" and 1 or 0)
    local f=Files.new(c,".",function()return 1000000000 end)
    local result=Sync.new(c,Runner.new(c,request)):run({plan={phase="preview",scope="active"},files=f})
    assert(not result.error and result.ready==1,result.error or "Failed to fetch article")
    local sync=c:state("last_sync")
    if case=="limited" then
        assert(sync.truncated and not sync.boundary and sync.count==1)
    else
        assert(sync.boundary=="2026-12-18T07:55:00Z")
    end
    local doc=c:page({location="new",tag="flight"}).rows[1]
    local path=assert(f:readable(doc.id))
    assert(doc.progress==0.25)
    assert(f:verify({})==0)
    c:edit(doc.id,"location","archive")
    c:edit(doc.id,"notes","Flight note")
    c.config:set("sync","reading_position",true)
    c:capture(path,nil,0.625)
    c:close()
    c=Catalog.open(path_db,true,settings)
    assert(c:page({location="archive",ready=true}).rows[1].id==doc.id)
    result=Sync.new(c,Runner.new(c,request)):run({plan={phase="changes"},send=true})
    assert(result.sent==2 and c:status().edits==1,result.error or "Unconfirmed move or note")
    assert(c:detail(doc.id).remote.location=="archive")
    assert(c:detail(doc.id).remote.notes=="Flight note")
    result=Sync.new(c,Runner.new(c,request)):run({plan={phase="changes"},progress=true})
    assert(result.sent==1 and c:status().edits==0,result.error or "Unconfirmed progress")
    assert(c:detail(doc.id).progress==0.625)
    result=Sync.new(c,Runner.new(c,request)):run({plan={phase="preview"},progress=true})
    assert(not result.error and c:detail(doc.id).fraction==0.8,"Reader advance missing")
    assert(c:detail(doc.id).seen)
    c:edit(doc.id,"seen",false)
    result=Sync.new(c,Runner.new(c,request)):run({plan={phase="changes"},send=true})
    assert(result.sent==1 and c:status().edits==0,result.error or "Unconfirmed unseen status")
    assert(c:detail(doc.id).remote.seen==false and c:detail(doc.id).fraction==0.8)
    assert(Files.new(c,".",function()return 1000000000 end):readable(doc.id)==path)
    c:close()
    return
end
local q=case=="raw" and {op="raw",url="https://readwise.io/pdf?x=1%2F2&token=example",path="sample.part"}
    or {op="list",page_size=1,cap=1024}
local res=require("kowise/transport").fetch(q,"dummy-test-token",ca)
if case=="oversized-chunk" then
    assert(res.oversize and res.bytes==0)
end
if case=="raw" then
    local h=assert(io.open(q.path,"rb"))
    local s=h:read("*a")
    h:close()
    assert(s=="%PDF-1.6\n\0\1\n%%EOF")
    assert(res.bytes==#s and res.digest==require("ffi/sha2").sha256(s))
end
assert(res.code==tonumber(expected),tostring(res.code).." "..tostring(res.reason))
"""


def openssl(*args):
    try:
        subprocess.run(["openssl", *args], check=True, capture_output=True)
    except subprocess.CalledProcessError as error:
        raise RuntimeError(error.stderr.decode()) from error


def check(temp, case, status, expected):
    host = "mismatch.invalid" if case == "wrong-name" else "readwise.io"
    if case == "update":
        host = "github.com"
    openssl("req", "-new", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-subj", "/CN=" + host, "-keyout", "peer.key", "-out", "peer.csr")
    san = f"DNS:{host}"
    if case == "update":
        san += ",DNS:release-assets.githubusercontent.com"
    Path("ext").write_text(f"subjectAltName={san}\nextendedKeyUsage=serverAuth\n")
    if case == "expired":
        # openssl x509 on Ubuntu 24.04 lacks -not_before and -not_after.
        Path("index").touch()
        Path("ca.cnf").write_text("""[ca]
default_ca = local
[local]
database = index
serial = serial
new_certs_dir = .
certificate = test.crt
private_key = test.key
default_md = sha256
policy = names
[names]
commonName = supplied
""")
        openssl("ca", "-batch", "-config", "ca.cnf", "-rand_serial", "-in", "peer.csr",
                "-out", "peer.crt", "-extfile", "ext", "-startdate", "20200101000000Z",
                "-enddate", "20210101000000Z")
    else:
        openssl("x509", "-req", "-in", "peer.csr", "-CA", "test.crt", "-CAkey", "test.key",
                "-CAcreateserial", "-out", "peer.crt", "-extfile", "ext", "-days", "1")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain("peer.crt", "peer.key")
    captured = []
    connected = []
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen(2)
        server.settimeout(4)

        failures = []

        def exchange(i):
            try:
                raw, _ = server.accept()
                connected.append(True)
                raw.settimeout(3)
                with raw, ctx.wrap_socket(raw, server_side=True) as peer:
                    data = bytearray()
                    while b"\r\n\r\n" not in data:
                        buf = peer.recv(8192)
                        if not buf:
                            break
                        data.extend(buf)
                    if data:
                        header, _, payload = data.partition(b"\r\n\r\n")
                        length = re.search(rb"content-length:\s*(\d+)", header.lower())
                        if length:
                            while len(payload) < int(length[1]):
                                chunk = peer.recv(8192)
                                if not chunk:
                                    break
                                payload.extend(chunk)
                        captured.append(bytes(header).lower())
                        body = b"%PDF-1.6\n\x00\x01\n%%EOF" if case == "raw" else b""
                        if case in ("library", "limited"):
                            assert b"authorization: token dummy-test-token" in captured[-1]
                            opened = "2026-12-01T12:00:00Z" if i < 11 else None
                            doc = dict(id="fixture", title="Flight", category="article", parent_id=None,
                                       notes="Flight note" if i >= 4 else None,
                                       tags={"tag": {"name": "flight"}}, saved_at="2026-12-01T10:12:34Z",
                                       first_opened_at=opened, last_opened_at=opened,
                                       location="archive" if i >= 4 else "new",
                                       reading_progress=0.8 if i >= 8 else 0.625 if i == 7 else 0.25)
                            patches = {3: {"location": "archive", "notes": "Flight note"},
                                       6: {"reading_progress": 0.625}, 10: {"seen": False}}
                            if i in patches:
                                assert captured[-1].startswith(b"patch /api/v3/update/fixture/ ")
                                assert json.loads(payload) == patches[i]
                                body = b'{"id":"fixture"}'
                            else:
                                assert captured[-1].startswith(b"get /api/v3/list/?")
                                if i == 0 and case == "limited":
                                    assert b"get /api/v3/list/?limit=1 " in captured[-1]
                                if i == 1:
                                    assert b"withhtmlcontent=true" in captured[-1]
                                    doc["html_content"] = "<p>A sample article.</p>"
                                cursor = "do-not-read" if case == "limited" and i == 0 else None
                                body = json.dumps(dict(results=[doc], nextPageCursor=cursor)).encode()
                        code, location = status, "https://readwise.io/redirected"
                        if case == "update":
                            assert b"authorization:" not in captured[-1] and b"cookie:" not in captured[-1]
                            if i == 0:
                                assert captured[-1].startswith(b"get /nimarb/kowise/releases/latest/download/kowise.update ")
                                location = "https://github.com/nimarb/kowise/releases/download/v1.3.0/kowise.update"
                            elif i == 1:
                                location = "https://release-assets.githubusercontent.com/file?signature=discard"
                            else:
                                assert captured[-1].startswith(b"get /file?signature=discard ")
                                code, body = 200, b"signed\0bytes"
                        reply = f"HTTP/1.1 {code} Test\r\nContent-Length: {len(body)}\r\nConnection: close\r\n"
                        reply += "Date: Fri, 18 Dec 2026 08:00:00 GMT\r\n"
                        if code == 302:
                            reply += f"Location: {location}\r\n"
                        if case == "oversized-chunk":
                            # Reject the declared length before allocating or waiting for the payload.
                            peer.sendall(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n")
                        else:
                            peer.sendall((reply + "\r\n").encode() + body)
            except (ssl.SSLError, ConnectionError):
                pass

        def serve():
            try:
                requests = 12 if case in ("library", "limited") else 1
                for i in range(3 if case == "update" else requests):
                    exchange(i)
            except Exception as error:
                failures.append(error)

        worker = threading.Thread(target=serve)
        worker.start()
        ca = ROOT / "data/ca-bundle.crt" if case == "untrusted" else temp / "test.crt"
        subprocess.run(["luajit", "-", ROOT, PLUGIN, str(server.getsockname()[1]), ca, str(expected), case],
                       input=CLIENT, text=True, timeout=8, check=True)
        worker.join()
        if failures:
            raise failures[0]
        assert connected, "Client never attempted TLS"
        if expected == 0 and case != "oversized-chunk":
            assert not captured, "A rejected peer received HTTP data"
        elif case in ("library", "limited"):
            assert len(captured) == 12
        elif case == "update":
            assert len(captured) == 3
        elif case == "raw":
            assert len(captured) == 1 and b"authorization:" not in captured[0]
            assert b"get /pdf?x=1%2f2&token=example " in captured[0]
        else:
            assert len(captured) == 1 and b"authorization: token dummy-test-token" in captured[0]
    print(case, "ok")


with tempfile.TemporaryDirectory() as d:
    os.chdir(d)
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-keyout", "test.key", "-out", "test.crt", "-days", "1",
            "-nodes", "-subj", "/CN=Kowise test CA", "-addext", "basicConstraints=critical,CA:TRUE")
    for args in [("valid", 204, 204), ("wrong-name", 204, 0), ("expired", 204, 0),
                 ("untrusted", 204, 0), ("no-redirect", 302, 302), ("raw", 200, 200),
                 ("update", 302, 200), ("oversized-chunk", 200, 0), ("library", 200, 200), ("limited", 200, 200)]:
        check(Path.cwd(), *args)
