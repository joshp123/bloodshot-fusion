"""Time the two installed Forecast titles in a disposable local Resolve project."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
from statistics import median
import sys
import time
from uuid import uuid4

HERE = Path(__file__).resolve().parent
SUPPORT = Path.home() / "Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion"
CACHE = Path(os.environ.get("BF_BENCH", Path.home() / "Library/Caches/BloodshotFusionBench")).resolve()
FRAMES = CACHE / "frames.txt"
SETTINGS = dict(
    colorScienceMode="davinciYRGBColorManagedv2",
    colorSpaceTimeline="DaVinci WG/Intermediate",
    colorSpaceOutput="Rec.709 Gamma 2.4",
    inputDRT="DaVinci", outputDRT="DaVinci", useInverseDRT="1",
    timelineInputResMismatchBehavior="scaleToCrop",
    timelineResolutionWidth="3840", timelineResolutionHeight="2160", timelineFrameRate="25",
)


def install():
    CACHE.mkdir(parents=True, exist_ok=True)
    path = SUPPORT / "Fuses/BFRead.fuse"
    path.parent.mkdir(parents=True, exist_ok=True)
    probe = (HERE / "BFRead.fuse.in").read_text().replace(
        '"__OUTPUT_PATH__"', json.dumps(str(FRAMES), ensure_ascii=False))
    if path.exists() and path.read_text() == probe:
        return
    with path.open("x") as f:
        f.write(probe)
    print("Installed test probe at", path)


def connect():
    root = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting"
    sys.path.append(os.environ.get("RESOLVE_SCRIPT_API", root) + "/Modules")
    os.environ.setdefault("RESOLVE_SCRIPT_LIB",
                          "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fusionscript.so")
    import DaVinciResolveScript
    app = DaVinciResolveScript.scriptapp("Resolve")
    if not app:
        raise RuntimeError("Start Resolve Studio with local scripting enabled")
    return app


@contextmanager
def project(app, directory):
    manager = app.GetProjectManager()
    library = manager.GetCurrentProjectLibrary()
    current = manager.GetCurrentProject()
    if library["ProjectLibraryType"] != "Local" or (current and (
            current.GetName() != "Untitled Project" or current.GetTimelineCount()
            or current.GetMediaPool().GetRootFolder().GetClipList()
            or current.GetMediaPool().GetRootFolder().GetSubFolderList())):
        raise RuntimeError("Use a fresh Resolve session in a local library")
    # Resolve returns to the root when a project closes. Use a unique
    # name there, then restore the project manager's folder selection.
    previous = []
    while manager.GetCurrentFolder():
        previous.append(manager.GetCurrentFolder())
        if not manager.GotoParentFolder():
            raise RuntimeError("Could not reach the library root")
    try:
        with scratch(manager, library, directory) as p:
            app.OpenPage("edit")
            yield p
    finally:
        if manager.GetCurrentProjectLibrary() == library:
            manager.GotoRootFolder()
            for part in reversed(previous):
                if not manager.OpenFolder(part):
                    raise RuntimeError("Could not restore the project manager folder")


@contextmanager
def scratch(manager, library, directory):
    name = "Forecast test " + uuid4().hex
    p = manager.CreateProject(name, str(directory))
    if not p:
        raise RuntimeError("Could not create the benchmark project")
    uid = p.GetUniqueId()
    try:
        for field, value in SETTINGS.items():
            if p.GetSetting(field) != value:
                p.SetSetting(field, value)
        for field in ("colorScienceMode", "colorSpaceTimeline", "colorSpaceOutput",
                      "timelineResolutionWidth", "timelineResolutionHeight"):
            if p.GetSetting(field) != SETTINGS[field]:
                raise RuntimeError(f"Unexpected {field}: {p.GetSetting(field)}")
        if p.GetSetting("perfRenderCacheMode") != "none":
            raise RuntimeError("Expected render cache off")
        if float(p.GetSetting("timelineFrameRate")) != 25:
            raise RuntimeError("Expected a 25 fps project")
        yield p
    finally:
        active = manager.GetCurrentProject()
        if (not uid or not active or active.GetUniqueId() != uid or active.GetName() != name
                or manager.GetCurrentProjectLibrary() != library or active.IsRenderingInProgress()):
            raise RuntimeError(f"Session changed. Left {name} intact.")
        if not manager.CloseProject(active):
            raise RuntimeError(f"Could not close {name}")
        manager.GotoRootFolder()
        if (manager.GetCurrentFolder() or name not in manager.GetProjectListInCurrentFolder()
                or not manager.DeleteProject(name)):
            raise RuntimeError(f"Could not remove {name}")


def title(p, name):
    t = p.GetMediaPool().CreateEmptyTimeline(name)
    assert t.SetStartTimecode("00:00:00:00") and t.SetMarkInOut(0, 321)
    try:
        clip = t.InsertFusionTitleIntoTimeline("BF " + name.replace("_", " "))
    finally:
        t.ClearMarkInOut("all")
    assert clip and clip.GetDuration() == 322, "Check title installation and length"
    comp = clip.GetFusionCompByIndex(1)
    group, = comp.GetToolList(False, "GroupOperator").values()
    assert group.GetInput("Sample2") == 19
    return t, comp, group


def select(p, graph, frame):
    t, comp, group = graph
    if p.GetCurrentTimeline().GetUniqueId() != t.GetUniqueId():
        assert p.SetCurrentTimeline(t)
    stamp = f"00:00:{frame // 25:02}:{frame % 25:02}"
    for _ in range(8):
        if t.GetCurrentTimecode() == stamp:
            return t, comp, group
        assert t.SetCurrentTimecode(stamp)
        time.sleep(0.035)
    raise RuntimeError("Playhead did not settle")


def render(p, graph, value, path):
    t, comp, group = select(p, graph, 36)
    probe = comp.FindTool("BFRead1")
    if not probe:
        comp.Lock()
        try:
            output = comp.FindTool("MediaOut1").Input.GetConnectedOutput()
            probe = comp.AddTool("Fuse.BFRead", -32768, -32768)
            assert probe and probe.ConnectInput("Source", output), "Check BFRead installation"
        finally:
            comp.Unlock()
    assert group.GetInput("Sample2") != value
    assert group.SetInput("Sample2", value) and group.GetInput("Sample2") == value
    FRAMES.write_text("")
    image = probe.FindMainOutput(1).GetValue(307)
    assert image and (image.Width, image.Height) == (3840, 2160)
    lines = FRAMES.read_text().splitlines()
    assert len(lines) == 323, "Missing probe results. Restart Resolve after installing the probe."
    rows = [list(map(float, s.split())) for s in lines[:-1]]
    assert [row[0] for row in rows] == list(range(322)) and len({row[3] for row in rows}) > 15
    path.write_text(FRAMES.read_text())
    print(path.stem, lines[-1], "s", flush=True)
    frame(t, 205)
    return rows[205][3]


def frame(t, f):
    result = t.ExportFrame(f, {"outputType": "encodedString", "encodedImageFormat": "png"})
    assert result["success"] and (result["width"], result["height"]) == (3840, 2160)
    return result["data"]


def edits(p, graphs):
    for field, f, a, b in [("Sample2", 207, 19, 44), ("Focus", 146, 5.4, 4.2),
                           ("Title", 88, "Rain chance", "Night watch")]:
        for name, graph in graphs.items():
            t, _, group = select(p, graph, f)
            targets = {}
            for v in (b, a):
                assert group.SetInput(field, v)
                last = frame(t, f)
                for _ in range(6):
                    current = frame(t, f)
                    if current == last:
                        break
                    last = current
                else:
                    raise RuntimeError(f"Unstable {field} reference")
                targets[v] = current
            assert targets[a] != targets[b], f"{field} did not change the picture"
            for v in (b, a) * 3:
                start = time.monotonic()
                assert group.SetInput(field, v)
                for retry in range(5):
                    if frame(t, f) == targets[v]:
                        break
                else:
                    raise RuntimeError(f"Stale frame after changing {field}")
                yield dict(name=name, field=field, ms=round(1000 * (time.monotonic() - start), 3),
                           retries=retry)


def report(directory):
    pairs, moves = [], []
    for trial in range(1, 5):
        times, changes = [], []
        for name in ("Forecast", "Forecast_GPU"):
            lines = (directory / f"trial{trial}-{name}.txt").read_text().splitlines()
            assert len(lines) == 323
            times.append(float(lines[-1]))
            changes.append(sum(float(s.split()[2]) for s in lines[136:162]) / 1000)
        pairs.append(times[0] / times[1])
        moves.append(changes[0] / changes[1])
        print(f"Pair {trial}: stock {times[0]:.3f}s  GPU {times[1]:.3f}s  {pairs[-1]:.2f}x")
    data = json.loads((directory / "edits.json").read_text())
    a, b = [median(r["ms"] for r in data if r["name"] == k) for k in ("Forecast", "Forecast_GPU")]
    print(f"Median paired speedup: {median(pairs):.2f}x whole, {median(moves):.2f}x moving")
    print(f"Median edit to matching PNG: {a:.2f}ms stock, {b:.2f}ms GPU, {a / b:.2f}x")


def run():
    directory = CACHE / uuid4().hex
    directory.mkdir(parents=True)
    print("Results in", directory, flush=True)
    with project(connect(), directory) as p:
        graphs = {k: title(p, k) for k in ("Forecast", "Forecast_GPU")}
        previous = {}
        for trial, value in enumerate((23, 31, 53, 19), 1):
            order = reversed(list(graphs)) if trial in (1, 4) else graphs
            for name in order:
                digit = render(p, graphs[name], value, directory / f"trial{trial}-{name}.txt")
                assert previous.get(name) != digit, "No change after invalidation"
                previous[name] = digit
        (directory / "edits.json").write_text(json.dumps(list(edits(p, graphs)), indent=2) + "\n")
    report(directory)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O so validation is enabled")
    if sys.argv[1:] == ["install"]:
        install()
    elif sys.argv[1:] == ["run"]:
        run()
    elif sys.argv[1:] == ["report"]:
        report(HERE / "measurements")
    else:
        raise SystemExit("Use compare.py install | run | report")
