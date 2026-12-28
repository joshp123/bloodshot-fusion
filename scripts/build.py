"""Stage one Blood program and package its two compiled outputs for Resolve."""

import fcntl
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "assets"


def pack(path, setting, media, kind):
    with ZipFile(path, "w") as archive:
        for location, source in [(path.stem + ".setting", setting)] + [
                ("art/" + m.name, m) for m in media]:
            info = ZipInfo(f"Edit/{kind}/Bloodshot Fusion/{location}")
            info.external_attr = 0o100644 << 16
            archive.writestr(info, source.read_bytes(), compress_type=ZIP_DEFLATED)


def build(cache, design, art):
    engine = cache / "bloodshot"
    src = engine / "src/examples/flagship/fusion"
    # Keep one stable Blood package for incremental builds. Only the inputs
    # and compiled executable are shared, so release the lock before zipping.
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        job = Path(tmp)
        with (cache / "build.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            src.mkdir(parents=True, exist_ok=True)
            for path in (ROOT / "src").glob("*.blood"):
                shutil.copyfile(path, src / path.name)
            shutil.copyfile(design, src / "design.blood")
            subprocess.run(["./scripts/bloodshot", "build", "fusion"], cwd=engine, check=True)
            shutil.copy(engine / "target/fusion", job / "fusion")
        for path in [ROOT / "gpu/Canvas.fuse.in", ROOT / "gpu/Bands.fuse.in",
                     ASSETS / "spartan.lua",
                     ASSETS / "LeagueSpartan-ExtraBold.ttf"]:
            shutil.copyfile(path, job / path.name)
        (job / "art").symlink_to(art)
        subprocess.run(["./fusion"], cwd=job, check=True)
        name = (job / "name").read_text()
        if not (name.isascii() and name.isalnum() and name[0].isalpha()):
            raise ValueError("Expected an alphanumeric scene ID starting with a letter")
        files = list(dict.fromkeys((job / "media").read_text().splitlines()))
        if any(Path(f).name != f or f.lower() == "spartan.png" for f in files):
            raise ValueError("Use media basenames, reserving spartan.png for the atlas")
        media = [art / f for f in files]
        kind = (job / "kind").read_text()
        if kind not in ("Effects", "Titles"):
            raise ValueError(f"Unknown template type {kind}")
        pack(job / f"BF {name}.drfx", job / f"{name}.setting", media, kind)
        fast = job / f"{name} GPU.setting"
        if fast.exists():
            extras = [ASSETS / "spartan.png", ASSETS / "OFL.txt"] if kind == "Titles" else []
            pack(job / f"BF {name} GPU.drfx", fast, media + extras, kind)
        kit = ROOT / "build" / name
        kit.mkdir(parents=True, exist_ok=True)
        # Prevent two simultaneous builds of the same ID from mixing files.
        with (cache / "build.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if not fast.exists() and (kit / f"BF {name} GPU.drfx").exists():
                raise ValueError("Existing GPU design. Choose a new ID for a stock-only design.")
            for out in [*job.glob("*.drfx"), *job.glob("*.fuse")]:
                shutil.copyfile(out, kit / out.name)
        print(f"Built {kit}")


if __name__ == "__main__":
    try:
        build(*(Path(a).resolve() for a in sys.argv[1:]))
    except subprocess.CalledProcessError as e:
        sys.exit(e.returncode)
