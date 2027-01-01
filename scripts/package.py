"""Build a deterministic, allowlisted plugin archive with no runtime state."""
import json
import re
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

root = Path(__file__).resolve().parents[1]
plugin = root / "kowise.koplugin"
out = root / "dist"
if out.is_symlink():
    raise ValueError("Expected a local dist directory")
out.mkdir(exist_ok=True)
target = out / (plugin.name + ".zip")

modules = """
    actions atomic browser catalog content db export file_state files media migrations notebook
    options outbox position preferences resize runner screen selection settings sources sync sync/previews sync/uploads sync/downloads sync/tags
    syncmenu tabs time transfer transport update
""".split()
files = {
    "_meta.lua": plugin / "_meta.lua",
    "main.lua": plugin / "main.lua",
    "app.lua": plugin / "app.lua",
    "bootstrap.lua": plugin / "bootstrap.lua",
    "updater.lua": plugin / "updater.lua",
    "update.pub": plugin / "update.pub",
    "update.current": plugin / "update.current",
    "kowise.json": root / "kowise.json.example",
}
for module in modules:
    name = "kowise/" + module + ".lua"
    files[name] = plugin / name
for name in ("NOTICE", "LICENSE"):
    files[name] = root / name


def update_payload(archive):
    """Make one text-only Lua chunk from the exact packaged app sources."""
    def read(name):
        return archive.read(plugin.name + "/" + name)

    version = re.search(rb'version="([0-9.]+)"', read("_meta.lua"))[1]
    if not re.fullmatch(rb"(0|[1-9]\d{0,3})(\.(0|[1-9]\d{0,3})){2}", version):
        raise ValueError("Invalid stable version")
    if not re.fullmatch(rb"[0-9a-f]{64}\n", read("update.pub")):
        raise ValueError("Expected a pinned Ed25519 public key")
    if b"local migrations = { current = 3 }" not in read("kowise/migrations.lua"):
        raise ValueError("Review update compatibility before shipping a new catalog schema")
    # The current updater chooses which app to start before any modules load.
    chunks = [
        b"KOWISE stable 1 3 202607010000 v" + version + b"\n",
        b"local function installer()\n",
        read("updater.lua"),
        b"\nend\nreturn installer(), function(...)\n",
    ]
    for module in modules:
        chunks.append(f'package.preload["kowise/{module}"]=function(...)\n'.encode())
        chunks.append(read("kowise/" + module + ".lua"))
        chunks.append(b"\nend\n")
    chunks.extend([read("app.lua"), b"\nend\n"])
    payload = b"".join(chunks)
    if len(payload) + 64 > 1024 * 1024:
        raise ValueError("Signed update exceeds device limit")
    return payload


with TemporaryDirectory(dir=out) as scratch:
    staged = Path(scratch) / target.name
    with ZipFile(staged, "w") as archive:
        for name, path in sorted(files.items()):
            if not path.is_file() or path.resolve() != path:
                raise ValueError(f"Expected regular file {name}")
            data = path.read_bytes()
            if name == "update.current" and data != b"base\n":
                raise ValueError("Expected a fresh install marker")
            if name == "kowise.json":
                token = json.loads(data).get("token")
                if token != "YOUR_READWISE_ACCESS_TOKEN":
                    raise ValueError("Restore the token placeholder in kowise.json.example before packaging")
                data = (json.dumps({"token": token}, indent=2) + "\n").encode()
            info = ZipInfo(plugin.name + "/" + name, (2026, 12, 18, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (0o100600 if name == "kowise.json" else 0o100644) << 16
            archive.writestr(info, data, compress_type=ZIP_DEFLATED, compresslevel=9)

    with ZipFile(staged) as archive:
        if archive.testzip() or len(archive.namelist()) != len(files):
            raise ValueError("Corrupt plugin archive")
        payload = Path(scratch) / "kowise.payload"
        payload.write_bytes(update_payload(archive))
    checksum = f"{sha256(staged.read_bytes()).hexdigest()}  {target.name}\n"
    sidecar = staged.with_suffix(".zip.sha256")
    sidecar.write_text(checksum)
    staged.replace(target)
    sidecar.replace(target.with_suffix(".zip.sha256"))
    payload.replace(out / payload.name)
print(checksum, end="")
