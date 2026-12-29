"""Build and check the two Windows screen saver archives from any Go host."""

import hashlib
import os
from pathlib import Path
import struct
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build" / "windows"
TARGETS = {"x64": ("amd64", 0x8664), "arm64": ("arm64", 0xAA64)}
SAVER = "Matrix v1.scr"


def check_executable(data, machine):
    """Require the expected 64-bit Windows GUI application, not a DLL."""
    if len(data) < 64 or data[:2] != b"MZ":
        raise ValueError("missing DOS header")
    header = struct.unpack_from("<I", data, 60)[0]
    if header + 94 > len(data) or data[header:header + 4] != b"PE\0\0":
        raise ValueError("missing PE header")

    def word(offset):
        return struct.unpack_from("<H", data, header + offset)[0]

    if word(4) != machine or word(24) != 0x20B:
        raise ValueError("wrong architecture or optional header")
    if word(22) & 0x2002 != 2 or word(92) != 2:
        raise ValueError("expected a GUI executable")
    for source in ("page/matrix.js", "page/matrix.css", "windows/settings.html"):
        if (ROOT / source).read_bytes() not in data:
            raise ValueError(f"missing embedded asset {source}")


def notices():
    """Include notices for the Go runtime and the code linked into the saver."""
    def go(*args):
        return Path(subprocess.check_output(["go", *args], cwd=ROOT, text=True).strip())

    edge = go("list", "-m", "-f", "{{.Dir}}", "github.com/wailsapp/go-webview2")
    sys = go("list", "-m", "-f", "{{.Dir}}", "golang.org/x/sys")
    runtime = go("env", "GOROOT")
    if not (runtime / "LICENSE").is_file() and runtime.name == "libexec":
        runtime = runtime.parent  # Homebrew installs the notice above GOROOT.
    sources = {
        "Go": runtime,
        "golang.org/x/sys": sys,
        "go-webview2": edge,
        "WebView2 loader": edge / "webviewloader",
    }
    return "\n".join(f"{name}\n\n{(folder / 'LICENSE').read_text(encoding='utf-8')}"
                     for name, folder in sources.items()).encode()


def build(label, arch, machine):
    env = dict(os.environ, GOOS="windows", GOARCH=arch, CGO_ENABLED="0",
               GOAMD64="v1", GOARM64="v8.0")
    folder = OUT / label
    folder.mkdir(parents=True, exist_ok=True)
    binary = folder / SAVER
    for args in [
        ["vet", "./windows"],
        ["test", "-c", "-o", folder / "windows.test.exe", "./windows"],
        ["build", "-trimpath", "-buildvcs=false", "-ldflags=-H=windowsgui -s -w",
         "-o", binary, "./windows"],
    ]:
        subprocess.run(["go", *args], cwd=ROOT, env=env, check=True)
    archive = OUT / f"Matrix-v1-windows-{label}.zip"
    members = {SAVER: binary.read_bytes(), "README.txt": (ROOT / "windows/README.txt").read_bytes(),
               "NOTICES.txt": notices()}
    with zipfile.ZipFile(archive, "w") as bundle:
        for name, contents in members.items():
            entry = zipfile.ZipInfo(name)
            entry.create_system = 0
            bundle.writestr(entry, contents, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(archive) as bundle:
        if bundle.namelist() != list(members) or any(
                bundle.read(name) != data for name, data in members.items()):
            raise ValueError("ZIP contents differ from build")
        check_executable(bundle.read(SAVER), machine)
    print(hashlib.sha256(archive.read_bytes()).hexdigest(), archive.name)


if __name__ == "__main__":
    subprocess.run(["go", "test", "-count=1", "./windows"], cwd=ROOT, check=True)
    for target, (architecture, machine_id) in TARGETS.items():
        build(target, architecture, machine_id)
