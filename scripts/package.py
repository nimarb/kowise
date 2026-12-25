"""Build a deterministic, allowlisted plugin archive with no runtime state."""
import json
from hashlib import sha256
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

root = Path(__file__).resolve().parents[1]
plugin = root / "kowise.koplugin"
out = root / "dist"
out.mkdir(exist_ok=True)
target = out / (plugin.name + ".zip")

modules = """
    actions browser catalog content db export file_state files media notebook operations
    options outbox position preferences resize runner screen selection settings sources sync syncmenu time transfer transport
""".split()
files = {
    "_meta.lua": plugin / "_meta.lua",
    "main.lua": plugin / "main.lua",
    "kowise.json": root / "kowise.json.example",
}
for module in modules:
    name = "kowise/" + module + ".lua"
    files[name] = plugin / name
for name in ("NOTICE", "LICENSE"):
    files[name] = root / name

staged = target.with_suffix(".zip.tmp")
with ZipFile(staged, "w") as archive:
    for name, path in sorted(files.items()):
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Expected regular file {name}")
        data = path.read_bytes()
        if name == "kowise.json":
            token = json.loads(data).get("token")
            if token != "YOUR_READWISE_ACCESS_TOKEN":
                raise ValueError("Restore the token placeholder in kowise.json.example before packaging")
            data = (json.dumps({"token": token}, indent=2) + "\n").encode()
        info = ZipInfo(plugin.name + "/" + name, (2026, 12, 18, 0, 0, 0))
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        archive.writestr(info, data, compress_type=ZIP_DEFLATED, compresslevel=9)

with ZipFile(staged) as archive:
    assert not archive.testzip()
    assert len(archive.namelist()) == len(files)
staged.replace(target)
checksum = f"{sha256(target.read_bytes()).hexdigest()}  {target.name}\n"
target.with_suffix(".zip.sha256").write_text(checksum)
print(checksum, end="")
