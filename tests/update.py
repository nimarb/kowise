"""Use an isolated installation, a disposable key and the built app payload."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def openssl(*args, data=None):
    return subprocess.check_output(["openssl", *args], input=data)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    plugin = root / "kowise.koplugin"
    shutil.copytree("kowise.koplugin", plugin)
    shutil.copytree("tests", root / "tests")
    key = openssl("genpkey", "-algorithm", "Ed25519", "-outform", "DER")
    public = openssl("pkey", "-inform", "DER", "-pubout", "-outform", "DER", data=key)
    (plugin / "update.pub").write_text(public[-32:].hex() + "\n")

    def sign(name, data):
        payload = root / "message"
        payload.write_bytes(data)
        signature = openssl("pkeyutl", "-sign", "-rawin", "-inkey", "/dev/stdin",
                            "-keyform", "DER", "-in", payload, data=key)
        (root / name).write_bytes(signature + data)

    actual = Path(sys.argv[1]).read_bytes()
    header, body = actual.split(b"\n", 1)
    # Keep both fixtures within the limit even when the real release fills it.
    next_version = "9.9.9"
    newer = header.rsplit(b" ", 1)[0] + f" v{next_version}\n".encode() + body
    sign("release", actual)
    sign("next", newer)
    sign("conflict", newer.rstrip(b"\n"))
    sign("wrong-schema", header.replace(b" 1 3 ", b" 1 4 ") + b"\n" + body)
    sign("future", header.replace(b"202607010000", b"209901010000") + b"\n" + body)
    subprocess.run(["luajit", "tests/update.lua", next_version], cwd=root, check=True)
