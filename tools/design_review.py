#!/usr/bin/env python3
"""Captures the real Punks app in a fixed set of scenes, so design changes can be compared.

    python tools/design_review.py --scene all
    python tools/design_review.py --scene library,selected --matrix full --label "denser rows"
    python tools/design_review.py --compare out/before out/after

Needs a build with capture (see docs/design-review.md). Standard library; Pillow,
if installed, adds the contact sheet and pixel differences.
"""
import argparse
import concurrent.futures
import html
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

from design_fixture import generate

try:
    from PIL import Image, ImageChops, ImageDraw
except ImportError:
    Image = None

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TIMEOUT = 60

# --- Scenes ------------------------------------------------------------------
# Steps are capture options. Targets are accessible names a redesign should keep
# (file names, "Search", "Find similar", "Index sounds"), or "key:NAME".
# A step only sees the backend's answer through --wait-for, and --wait-for only
# sees controls that are not there yet, which is why some scenes play a sound to
# its end ("Pause", then "Start") before going on.


def wait(name):
    return ["--wait-for", name]


def click(name):
    return ["--click", name]


def press(key):
    return ["--press", key]


def heard(name):
    """Selects a sound of over a second and lets it finish, so the frame is stopped and settled."""
    return wait(name) + click(name) + wait("Pause") + wait("Start")


def searched(text, result):
    return click("Search") + ["--type", text, "--advance", "200"] + wait(result)


# Keeps the pointer's tooltip and hover state out of the frame.
AWAY = ["--hover", "key:audition-volume-label"]

PICK = "808 Kick - Long.wav"


def arrowed(downs):
    """Selects the pick from the keyboard, which works however little of the list fits."""
    return wait(PICK) + press("Down") * downs + wait("Pause") + wait("Start")


# The pick is the first file in "Session picks", and the first after one folder in "Drum kits".
INDEX = arrowed(2) + press("s") + wait("Index sounds")
# "Fit the map" appears with the matches. Nothing is played until then: caching a
# waveform writes to the library's database while the indexer is using it. Playing
# the reference afterwards gives the search and the status line time to arrive; the
# second time leaves focus in the same place however early the results came.
REPLAY = click("Play reference") + wait("Pause") + wait("Start")
# The advance finishes the change to the workspace of similar sounds. B then plays
# the closest match, which is chosen already.
EXTRA = [] # more options for every capture, from --extra
OPEN = ["--advance", "300"]
FIRST = press("b") + wait("Pause") + wait("Start")
TWINS = (wait("Pluck take 01.wav") + press("Down") + wait("Pause") + wait("Start") + press("s") + wait("Index sounds")
         + click("Index sounds") + wait("Fit the map") + OPEN + REPLAY + FIRST)
# A row, since a narrow window has no map.
SIMILAR = INDEX + click("Index sounds") + wait("Kick 07 - Sub.wav") + OPEN + REPLAY + FIRST
LENS = (SIMILAR + press("l") + click("Darker to brighter") + press("right") * 6 + click("Short tail to long tail") + press("left") * 3
        + wait("Hat 05 - Pedal.wav") + click("Kept lenses") + click("Keep this lens") + ["--advance", "300"])

# name, folder in the fixture (None: no folder), steps, and what differs.
SCENES = {
    "first-launch": (None, [], {}),
    "library": ("", wait("Drum kits"), {}),
    "folder": ("Drum kits", wait(PICK), {}),
    "selected": ("Session picks", arrowed(1), {}),
    # Caught mid-playback: the playhead and time differ from run to run.
    "playing": ("Session picks", wait("90 BPM Break Loop.wav") + click("90 BPM Break Loop.wav")
                + wait("Pause") + AWAY, {"varies": True}),
    "search": ("", wait("Drum kits") + searched("kick", PICK), {}),
    # Nothing new appears when a search finds nothing, so stopping a long sound is what
    # delivers the answer.
    "no-results": ("Session picks", wait(PICK) + click("90 BPM Break Loop.wav") + wait("Pause")
                   + searched("zzqx", "Pause") + click("Stop") + wait("Start") + AWAY, {}),
    "similar-ask": ("Drum kits", INDEX + AWAY, {}),
    "similar": ("Drum kits", SIMILAR + AWAY, {}),
    "similar-attack": ("Drum kits", SIMILAR + click("Attack") + REPLAY + FIRST + AWAY, {}),
    # Part of the way through each change. Alicorn moves these, not Punks.
    "similar-opening": ("Drum kits", INDEX + click("Index sounds") + wait("Fit the map") + ["--advance", "70"], {"varies": True, "running": True}),
    "similar-closing": ("Drum kits", SIMILAR + press("escape") + wait("Folders in this location") + ["--advance", "70"], {"varies": True, "running": True}),
    "similar-reranking": ("Drum kits", SIMILAR + press("l") + click("Darker to brighter") + press("right") * 6 + wait("Hat 05 - Pedal.wav") + ["--advance", "60"], {"varies": True, "running": True}),
    # From match to match: the second reference, with the first behind it.
    "similar-again": ("Drum kits", SIMILAR + press("r") + REPLAY + FIRST + AWAY, {}),
    "similar-unheard": ("Drum kits", INDEX + click("Index sounds") + wait("Fit the map") + OPEN + REPLAY + AWAY, {}),
    "map-zoomed": ("Drum kits", SIMILAR + click("Zoom the map in") * 3 + AWAY, {}),
    # A or B outside what the map shows, both, and the way back to the two of them.
    # The wheel goes in on a place, so these are where one of them is, or neither.
    "map-away-one": ("Drum kits", SIMILAR + click("Zoom the map in") * 7 + click("Show B on the map") + AWAY, {}),
    "map-away-both": ("Drum kits", SIMILAR + ["--scroll", "330,480,9"] * 4 + AWAY, {}),
    # What lies near B is all that is listed.
    "map-picked": ("Drum kits", SIMILAR + press("n") + wait("List all the matches again") + REPLAY + AWAY, {}),
    # A lens over the list, with where B stands, and the lenses that were kept.
    "lens": ("Drum kits", LENS + AWAY, {}),
    "lens-menu": ("Drum kits", LENS + click("Kept lenses") + wait("Forget this lens"), {}),
    "map-pair": ("Drum kits", SIMILAR + click("Fit the comparison") + AWAY, {}),
    # The other measurements an axis can have.
    "map-axes": ("Drum kits", SIMILAR + click("Measure across: Attack") + click("Brightness") + click("Measure up: Tail") + click("Active duration") + AWAY, {}),
    # Sounds so alike that A and B are one marker, and the same crowd spread out.
    "map-together": ("Reference/Near twins", TWINS + AWAY, {}),
    "map-spread": ("Reference/Near twins", wait("Pluck take 01.wav") + click("Settings") + ["--advance", "400", "--scroll", "950,300,-20", "--advance", "300"] + click("Spread crowded sounds (trial)")
                   + press("escape") + ["--advance", "400"] + TWINS + ["--hover", "key:sound-map", "--advance", "400"], {}),
    "map-axis-menu": ("Drum kits", SIMILAR + click("Measure up: Tail"), {}),
    "settings": ("Session picks", arrowed(1) + click("Settings") + ["--advance", "400"] + AWAY, {}),
    "settings-indexed": ("Drum kits", SIMILAR + click("Settings") + ["--advance", "400"] + AWAY, {}),
    "played": ("Session picks", heard("90 BPM Break Loop.wav") + click("Waveform position") + AWAY, {}),
    "waveform-zoomed": ("Session picks", heard("Bass - Round.wav") + click("Zoom in") * 12 + AWAY, {}),
    # The sound without the silence around it, and that silence skipped.
    "sound-view": ("Reference/Silences", heard("Snare - Late.wav") + click("View the sound") + AWAY, {}),
    "silent-tail": ("Reference/Silences", heard("Kick - Silent tail.wav") + AWAY, {}),
    "silence-skipped": ("Reference/Silences", heard("Kick - Silent tail.wav") + click("Settings") + click("Skip trailing silence") + ["--advance", "400"] + press("escape") + ["--advance", "400"] + AWAY, {}),
    "filter-chips": ("Session picks", arrowed(1) + click("Filters") + click("1 to 5 s") + wait("Clear") + wait("Bass - Round.wav") + click("Filters") + AWAY, {}),
    "filters": ("Session picks", arrowed(1) + click("Filters") + click("1 to 5 s") + wait("Clear") + AWAY, {}),
    "favorites": ("Session picks", arrowed(1) + press("f") + click("Favorites") + press("Down") + wait("Pause") + wait("Start") + AWAY, {}),
    # The refusal brings no new control, so the loop is played through while it arrives.
    "too-long": ("Session picks", wait(PICK) + click("90 BPM Break Loop.wav") + wait("Pause")
                 + click("Stop") + wait("Start") + press("s") + wait("Play reference")
                 + click("Play reference") + wait("Pause") + wait("Start") + AWAY, {}),
    "long-names": ("Reference/Long names",
                   heard("Kick - Layered 909 Plus Acoustic Room Mic Parallel Compressed Saturated Resampled Twice.wav")
                   + AWAY, {}),
    "unicode": ("Reference/Unicode names", heard("Bassdrum Ø Überlang.wav") + AWAY, {}),
    # Without audio nothing plays, so clearing a search is what delivers the selection.
    "audio-unavailable": ("Session picks", wait(PICK) + searched("clap", "Clap - Dry.wav") + click("Clap - Dry.wav")
                          + press("escape") + wait("90 BPM Break Loop.wav"), {"no_audio": True}),
    "keyboard": ("Session picks", heard(PICK) + press("shift+Tab") + press("Tab") + AWAY, {}),
    "context-menu": ("Session picks", heard(PICK) + press("Context_Menu"), {}),
    "many-files": ("One-shots/Percussion hits", wait("Perc 001.wav"), {"varies": True}),
}

# Changes, drawn as several moments of one run and checked. The last step begins the
# change, or waits for the answer that does.
FRAMES = "0,50,100,200"
STILL = ["audition-deck"]
# All that may change while a sound plays on: the playheads, the figures and the lamp.
PLAYING = ("thumbnail-heard", "waveform-heard", "waveform-playhead", "audition-status-indicator", "waveform-current-time")
# No part goes farther than this in a sixtieth of a second, in logical pixels.
JUMP = 90
OPENED = INDEX + click("Index sounds") + wait("Fit the map")
# A search by sound that is held up for a while ("delay", in milliseconds), a frame every
# 33 ms: what is seen while it goes on, and how its results come. They are also joined to
# a film, motion.mp4, where ffmpeg is installed. BACK is the library, once indexed.
BACK = OPENED + ["--advance", "900"] + press("escape") + wait("Folders in this location") + ["--advance", "900"]
ASKED = press("s") + wait("Overall")
MOTION = {
    "search-instant": ("Drum kits", BACK + press("s") + wait("Fit the map"), {"film": True}),
    "search-100-ms": ("Drum kits", BACK + ASKED + ["--advance", "100"] + wait("Fit the map"), {"film": True, "delay": 100}),
    "search-500-ms": ("Drum kits", BACK + ASKED + ["--advance", "500"] + wait("Fit the map"), {"film": True, "delay": 500}),
    "search-5-s": ("Drum kits", BACK + ASKED + ["--advance", "5000"] + wait("Fit the map"), {"film": True, "delay": 5000}),
    "search-goes-on": ("Drum kits", BACK + ASKED, {"film": True, "delay": 5000, "goes_on": True}),
    "search-cancelled": ("Drum kits", BACK + ASKED + ["--advance", "110"] + press("escape") + wait("Folders in this location"), {"film": True, "delay": 5000}),
    # The next sound is asked about while the first search is still under way.
    "search-replaced": ("Drum kits", BACK + ASKED + ["--advance", "300"] + press("escape") + wait("Folders in this location") + click("Clap 01 - Wide.wav")
                        + wait("Pause") + wait("Start") + press("s") + wait("Overall") + ["--advance", "400"] + wait("Fit the map"), {"film": True, "delay": 400}),
    "search-from-match": ("Drum kits", BACK + press("s") + wait("Fit the map") + ["--advance", "900"] + press("r") + wait(PICK), {"film": True, "delay": 700}),
    "search-refused": ("Session picks", wait(PICK) + click("90 BPM Break Loop.wav") + wait("Pause") + click("Stop") + wait("Start") + press("s") + wait("key:similar-state-message"), {"film": True}),
    "search-reduced-motion": ("Drum kits", wait(PICK) + click("Settings") + ["--advance", "400"] + click("Reduce motion") + press("escape") + ["--advance", "400"]
                              + BACK + ASKED + ["--advance", "500"] + wait("Fit the map"), {"film": True, "delay": 500}),
    "similar-opens": ("Drum kits", OPENED, {}),
    "similar-closes": ("Drum kits", SIMILAR + press("escape") + wait("Folders in this location"), {}),
    "similar-turned-back": ("Drum kits", OPENED + ["--advance", "70"] + press("escape") + wait("Folders in this location"), {}),
    "ranked-anew": ("Drum kits", SIMILAR + press("l") + click("Darker to brighter") + press("right") * 6 + wait("Hat 05 - Pedal.wav"), {}),
    "settings-open": ("Session picks", wait(PICK) + click("Settings"), {}),
    "settings-close": ("Session picks", wait(PICK) + click("Settings") + ["--advance", "400"] + press("escape"), {}),
    "settings-turned-back": ("Session picks", wait(PICK) + click("Settings") + ["--advance", "70"] + press("escape"), {}),
    "another-tab": ("Session picks", wait(PICK) + click("New tab"), {}),
    # Every sound goes to where the new measurement has it, with rings, names and line.
    "map-measures-anew": ("Drum kits", SIMILAR + ["--advance", "600"] + click("Measure across: Attack") + click("Brightness"), {}),
    "map-measures-twice": ("Drum kits", SIMILAR + ["--advance", "600"] + click("Measure across: Attack") + click("Brightness") + ["--advance", "70"]
                           + click("Measure up: Tail") + click("Low end"), {}),
    "map-fitted": ("Drum kits", SIMILAR + click("Zoom the map in") * 3 + ["--advance", "600"] + click("Fit the map"), {}),
    # Long enough after the start for the rows to have come in.
    "plays": ("Session picks", wait("90 BPM Break Loop.wav") + click("90 BPM Break Loop.wav") + wait("Pause") + AWAY + ["--advance", "900"], {"plays": True}),
}

BASE = ("1100x760", 1.0)
REQUIRED = [("360x720", 1.0), ("800x600", 1.0), ("1920x1080", 1.0), ("2560x1440", 1.0), ("1100x760", 1.5)]
FULL = [("960x720", 1.0), ("1280x800", 1.0)]
VARIED_SCENES = ("library", "selected", "similar", "filters", "settings")


def variant_id(scene, size, text_scale):
    name = f"{scene}@{size}"
    return name if text_scale == 1.0 else f"{name}-text{text_scale}"


def plan(names, matrix):
    jobs = [(name, *BASE) for name in names]
    extra = REQUIRED + (FULL if matrix == "full" else [])
    jobs += [(name, size, scale) for name in names if name in VARIED_SCENES for size, scale in extra]
    return jobs


# --- Capture -----------------------------------------------------------------

def find_exe():
    name = "punks.exe" if os.name == "nt" else "punks"
    for folder in ("target/windows-x86_64/debug", "target/debug", "target/windows-x86_64/release", "target/release"):
        path = os.path.join(ROOT, folder, name)
        if os.path.exists(path):
            return path
    sys.exit("No Punks executable found. Build with capture first, or pass --exe.")


def capture(exe, fixture, work, out, job, renderer):
    scene, size, text_scale = job
    folder, steps, options = SCENES[scene]
    ident = variant_id(*job)
    result = {"id": ident, "scene": scene, "size": size, "text_scale": text_scale,
              "varies": options.get("varies", False), "problem": None}
    # A fresh copy, because indexing writes into it. The fixed tail keeps the
    # breadcrumbs, which are on screen, the same from run to run.
    library = os.path.join(work, ident, "Home", "Producer", "Samples")
    shutil.copytree(fixture, library)
    destination = os.path.join(out, ident)
    os.makedirs(destination, exist_ok=True)
    for stale in ("frame.png", "frame.json", "tree.json", "metrics.json"):
        if os.path.exists(os.path.join(destination, stale)):
            os.remove(os.path.join(destination, stale))
    command = [exe, "--no-settings"]
    if options.get("no_audio"):
        command.append("--no-audio")
    if renderer:
        command.append(f"--renderer={renderer}")
    if folder is not None:
        command += ["--folder", os.path.join(library, *folder.split("/")) if folder else library]
    command += ["--capture", os.path.join(destination, "frame"), "--size", size]
    if text_scale != 1.0:
        command += ["--text-scale", str(text_scale)]
    if options.get("running"):
        command += ["--motion", "running"]
    command += EXTRA + steps
    started = time.monotonic()
    try:
        run = subprocess.run(command, capture_output=True, timeout=TIMEOUT, cwd=ROOT)
        if run.returncode != 0:
            lines = run.stderr.decode("utf-8", "replace").strip().splitlines()
            result["problem"] = next((line for line in lines if line.startswith("capture failed")),
                                     lines[-1] if lines else f"exit status {run.returncode}")
    except subprocess.TimeoutExpired:
        result["problem"] = f"timed out after {TIMEOUT} s"
    result["seconds"] = round(time.monotonic() - started, 1)
    tree_path = os.path.join(destination, "tree.json")
    if os.path.exists(os.path.join(destination, "frame.json")):
        os.replace(os.path.join(destination, "frame.json"), tree_path)
        with open(tree_path, encoding="utf-8") as f:
            tree = json.load(f)
        result["renderer"] = tree.get("renderer")
        result["metrics"] = metrics(tree)
        write_json(os.path.join(destination, "metrics.json"), result["metrics"])
    elif not result["problem"]:
        result["problem"] = "nothing was written"
    result["image"] = os.path.exists(os.path.join(destination, "frame.png"))
    shutil.rmtree(os.path.join(work, ident), ignore_errors=True)
    return result


def motion_problems(series, options):
    """What a change must not do, from the report that --frames writes."""
    problems = []
    for change in series["changes"]:
        for name in STILL:
            for line in change["lines"]:
                if line.startswith(name + ":") and not line.endswith(": unchanged"):
                    problems.append(f'{change["from"]} to {change["to"]}: {line}')
    for frame in series["frames"]:
        for ghost in frame["unseen_but_reachable"]:
            problems.append(f'{frame["ms"]} ms: {ghost}')
    step = series["largest_step"]
    if step and step["pixels"] > JUMP:
        problems.append(f'{step["part"]} jumped {step["pixels"]} px at {step["ms"]} ms')
    rest = series["frames"][-1]
    if options.get("plays"):
        for change in series["changes"][1:]:
            problems += [f'{change["from"]} to {change["to"]}, while it plays: {line}' for line in change["lines"]
                         if not line.startswith(PLAYING + tuple(STILL))]
        return problems
    if options.get("goes_on"):
        return problems
    if rest["moving"]:
        problems.append(f'never came to rest: {", ".join(rest["moving"])}')
    if rest["waits_for"]:
        problems.append(f'at rest it still waits for {", ".join(rest["waits_for"])}')
    return problems


def make_film(folder):
    """The moments as they pass, then the last for a second."""
    listing = os.path.join(folder, "film.txt")
    moments = [f"motion-{33 * i}.png" for i in range(24)] + ["motion-rest.png"]
    with open(listing, "w", encoding="utf-8") as f:
        for name in moments:
            f.write(f"file '{name}'\nduration {1 if name == moments[-1] else 0.033}\n")
        f.write(f"file '{moments[-1]}'\n")
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-i", listing, "-vf", "fps=30,format=yuv420p",
                    os.path.join(folder, "motion.mp4")], check=False)
    os.remove(listing)


def motion_capture(exe, fixture, work, out, name):
    folder, steps, options = MOTION[name]
    library = os.path.join(work, name, "Home", "Producer", "Samples")
    shutil.copytree(fixture, library)
    destination = os.path.join(out, name)
    shutil.rmtree(destination, ignore_errors=True)
    os.makedirs(destination)
    path = os.path.join(destination, "motion")
    frames = ",".join(str(33 * i) for i in range(24)) if options.get("film") else FRAMES
    command = [exe, "--no-settings", f'--search-delay={options.get("delay", 0)}',
               "--folder", os.path.join(library, *folder.split("/")), "--capture", path,
               "--size", BASE[0], "--frames", frames] + [a for s in STILL for a in ("--watch", s)] + EXTRA + steps
    try:
        done = subprocess.run(command, capture_output=True, timeout=TIMEOUT, cwd=ROOT)
        problems = [done.stderr.decode("utf-8", "replace").strip().splitlines()[-1]] if done.returncode else []
    except subprocess.TimeoutExpired:
        problems = [f"timed out after {TIMEOUT} s"]
    series = load(path + ".json") if not problems else None
    if series:
        problems = motion_problems(series, options)
        if options.get("film") and shutil.which("ffmpeg"):
            make_film(destination)
    shutil.rmtree(os.path.join(work, name), ignore_errors=True)
    return {"id": name, "problems": problems, "series": series}


def motion_run(exe, out, names):
    os.makedirs(out, exist_ok=True)
    work = tempfile.mkdtemp(prefix="punks-motion-")
    try:
        fixture = os.path.join(work, "fixture")
        generate(fixture)
        # One after another: a busy disk would put the answers at other moments.
        results = [motion_capture(exe, fixture, work, out, name) for name in names]
    finally:
        shutil.rmtree(work, ignore_errors=True)
    body = []
    for r in results:
        bad = "".join(f'<p class="bad">{html.escape(p)}</p>' for p in r["problems"])
        lines = []
        for change in (r["series"] or {}).get("changes", []):
            lines += [f'{change["from"]} to {change["to"]}:'] + ["  " + line for line in change["lines"]]
        strip = f'<a href="{r["id"]}/motion.png"><img src="{r["id"]}/motion.png" loading="lazy"></a>' if r["series"] else ""
        text = html.escape("\n".join(lines))
        if os.path.exists(os.path.join(out, r["id"], "motion.mp4")):
            strip = f'<video src="{r["id"]}/motion.mp4" controls loop muted></video>' + strip
        body.append(f'<h2>{r["id"]}</h2>{bad}{strip}<details><summary>what changed</summary><pre>{text}</pre></details>')
    page(os.path.join(out, "index.html"), f"Punks in motion, {FRAMES} ms and at rest", "\n".join(body))
    failed = [r for r in results if r["problems"]]
    print(f"{len(results) - len(failed)}/{len(results)} changes are sound -> {os.path.join(out, 'index.html')}")
    for r in failed:
        for problem in r["problems"]:
            print(f"FAILED {r['id']}: {problem}")
    return 1 if failed else 0


# --- Metrics -----------------------------------------------------------------

def intersect(a, b):
    left, top = max(a[0], b[0]), max(a[1], b[1])
    right, bottom = min(a[0] + a[2], b[0] + b[2]), min(a[1] + a[3], b[1] + b[3])
    return [left, top, max(0, right - left), max(0, bottom - top)]


def inside(rect, other, slack=0.5):
    return (rect[0] >= other[0] - slack and rect[1] >= other[1] - slack
            and rect[0] + rect[2] <= other[0] + other[2] + slack
            and rect[1] + rect[3] <= other[1] + other[3] + slack)


def element_name(semantic):
    return semantic.get("name") or semantic.get("value") or ""


def metrics(tree):
    nodes = {n["id"]: n for n in tree["nodes"]}
    semantics = tree["semantics"]
    viewport = [0, 0, *tree["viewport"]]
    height = viewport[3]

    def ancestors(node_id):
        while node_id in nodes:
            yield node_id
            node_id = nodes[node_id]["parent"]

    # Controls: what assistive technology can act on and that is drawn somewhere.
    controls = []
    for s in semantics:
        node = nodes.get(s.get("node"))
        if node and s["actions"] and "bounds" in node:
            controls.append((s, node))

    regions = [n for n in tree["nodes"] if n["kind"] == "Scroll_Region"]
    results = next((n for n in regions if n.get("key") == "audio-results" or "result" in n.get("label", "").lower()),
                   None)
    in_region = {s["id"] for s, n in controls if any(nodes[a]["kind"] == "Scroll_Region" for a in ancestors(n["parent"]))}

    rows = []
    if results:
        rows = [(s, n) for s, n in controls if results["id"] in ancestors(n["parent"])]
    full_rows = [s for s, n in rows
                 if n["bounds"][3] > 0 and inside(n["bounds"], intersect(n["clip"], viewport))]

    # The deck: its key, or else the smallest container of the waveform and Stop.
    deck = next((n for n in tree["nodes"] if n.get("key") == "audition-deck"), None)
    if not deck:
        chains = [list(ancestors(s["node"])) for s in semantics
                  if element_name(s) in ("Waveform position", "Stop") and s.get("node") in nodes]
        if len(chains) >= 2:
            deck = next((nodes[a] for a in chains[0] if all(a in c for c in chains[1:])), None)

    cut_off = [element_name(s) for s, n in controls
               if s["id"] not in in_region and not inside(n["bounds"], intersect(n["clip"], viewport), 1)]
    outside = [element_name(s) for s, n in controls
               if s["id"] not in in_region and not inside(n["bounds"], viewport, 1)]

    pressable = [(s, n, intersect(intersect(n["bounds"], n["clip"]), viewport)) for s, n in controls
                 if set(s["actions"]) - {"Focus"} and not s["role"].startswith("Menu")]  # menus cover on purpose
    overlaps = []
    for i, (a, an, ar) in enumerate(pressable):
        for b, bn, br in pressable[i + 1:]:
            over = intersect(ar, br)
            if over[2] > 1 and over[3] > 1 and an["id"] not in ancestors(bn["id"]) and bn["id"] not in ancestors(an["id"]):
                overlaps.append([element_name(a), element_name(b)])

    # Text cut by its container. Rows half scrolled out of a list are not a fault.
    clipped = []
    for n in tree["nodes"]:
        if n["kind"] != "Text" or "bounds" not in n or n["bounds"][2] <= 0:
            continue
        if any(nodes[a]["kind"] == "Scroll_Region" for a in ancestors(n["parent"])):
            continue
        visible = intersect(intersect(n["bounds"], n["clip"]), viewport)
        if visible[2] * visible[3] < n["bounds"][2] * n["bounds"][3] - n["bounds"][2]:
            text = next((element_name(s) for s in semantics if s.get("node") == n["id"]), "")
            clipped.append(text or str(n.get("key", "")))

    focus = next((s for s in semantics if s["id"] == tree["focus"]["semantic"]), None)
    share = lambda n: round(intersect(n["bounds"], viewport)[3] / height, 3) if n else None
    return {
        "visible_result_rows": len(full_rows) if results else 0,
        "results_height_share": share(results),
        "deck_height_share": share(deck),
        "clipped_text": clipped,
        "missing_glyph_nodes": sum(1 for n in tree["nodes"] if n.get("missing_glyphs")),
        "controls_outside_window": outside,
        "controls_cut_off": cut_off,
        "overlapping_controls": overlaps,
        "unnamed_controls": [s["role"] for s, _ in controls if not element_name(s)],
        "ghost_semantics": [f'{s["role"]} {element_name(s)}'.strip() for s in semantics
                            if not s.get("node") and s["role"] != "Text_Run"],
        "focus": {"name": element_name(focus) if focus else None, "visible": tree["focus"]["visible"]},
        "motion_active": tree["frame"]["motion_active"],
        "wake_pending": tree["frame"]["wake_pending"],
    }


def count(value):
    return len(value) if isinstance(value, list) else value


# --- Output ------------------------------------------------------------------

def write_json(path, value):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(value, f, indent=1, ensure_ascii=False)


def page(path, title, body):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"""<!doctype html><meta charset="utf-8"><title>{html.escape(title)}</title>
<style>body{{font:14px system-ui,sans-serif;background:#111;color:#ddd;margin:24px}}
img{{max-width:100%;border:1px solid #444}}.row{{display:flex;gap:12px;align-items:flex-start}}.row>div{{flex:1;min-width:0}}
pre{{white-space:pre-wrap;background:#1b1b1b;padding:8px}}a{{color:#8cf}}.bad{{color:#f88}}</style>
<h1>{html.escape(title)}</h1>
{body}""")


def index_page(out, label, results):
    body = []
    for r in results:
        problem = f'<p class="bad">{html.escape(r["problem"])}</p>' if r["problem"] else ""
        summary = {k: count(v) for k, v in r.get("metrics", {}).items() if k != "focus"}
        image = f'<img src="{r["id"]}/frame.png" loading="lazy">' if r["image"] else ""
        body.append(f'<h2 id="{r["id"]}">{r["id"]}</h2>{problem}'
                    f'<p><a href="{r["id"]}/tree.json">tree</a> <a href="{r["id"]}/metrics.json">metrics</a></p>'
                    f'<pre>{html.escape(json.dumps(summary))}</pre>{image}')
    page(os.path.join(out, "index.html"), f"Punks design review {label}".strip(), "\n".join(body))


def contact_sheet(out, results):
    if Image is None:
        print("note: Pillow is not installed, so no contact sheet")
        return
    cell, label, columns = 440, 18, 4
    shots = [r for r in results if r["image"]]
    if not shots:
        return
    sheet = Image.new("RGB", (cell * columns, (cell * 3 // 4 + label) * -(-len(shots) // columns)), (20, 20, 20))
    draw = ImageDraw.Draw(sheet)
    for i, r in enumerate(shots):
        x, y = cell * (i % columns), (cell * 3 // 4 + label) * (i // columns)
        with Image.open(os.path.join(out, r["id"], "frame.png")) as image:
            image = image.convert("RGB")
            image.thumbnail((cell - 8, cell * 3 // 4 - 4))
            sheet.paste(image, (x + 4, y + label))
        draw.text((x + 4, y + 4), r["id"] + ("  FAILED" if r["problem"] else ""), fill=(230, 230, 230))
    sheet.save(os.path.join(out, "contact-sheet.png"))


def run(exe, out, jobs, label, renderer):
    os.makedirs(out, exist_ok=True)
    work = tempfile.mkdtemp(prefix="punks-design-")
    started = time.monotonic()
    try:
        fixture = os.path.join(work, "fixture")
        generate(fixture)
        # The first start of a new executable can take far longer than the rest,
        # while Windows scans it, and a start that is cut off begins that again.
        subprocess.run([exe, "--no-settings", "--capture", os.path.join(work, "first"), "--size", "360x720"],
                       capture_output=True, timeout=300, cwd=ROOT)
        # Indexing keeps the disk busy: several at once are slower than one after
        # another, and slow enough for a step to give up waiting.
        with concurrent.futures.ThreadPoolExecutor(2) as quick, concurrent.futures.ThreadPoolExecutor(1) as indexing:
            started_jobs = [(indexing if "Fit the map" in SCENES[job[0]][1] else quick)
                            .submit(capture, exe, fixture, work, out, job, renderer) for job in jobs]
            results = [f.result() for f in started_jobs]
    finally:
        shutil.rmtree(work, ignore_errors=True)
    seconds = round(time.monotonic() - started, 1)
    write_json(os.path.join(out, "summary.json"), {"label": label, "seconds": seconds, "captures": results})
    index_page(out, label, results)
    contact_sheet(out, results)
    failed = [r for r in results if r["problem"]]
    print(f"{len(results) - len(failed)}/{len(results)} captures in {seconds} s -> {os.path.join(out, 'index.html')}")
    for r in failed:
        print(f"FAILED {r['id']}: {r['problem']}")
    return results


# --- Compare -----------------------------------------------------------------

def pixel_difference(before, after, target=None):
    """Percent of pixels that differ; None without Pillow or both images."""
    if Image is None or not (os.path.exists(before) and os.path.exists(after)):
        return None
    with Image.open(before) as a, Image.open(after) as b:
        a, b = a.convert("RGB"), b.convert("RGB")
        if a.size != b.size:
            return 100.0
        r, g, bl = ImageChops.difference(a, b).split()
        mask = ImageChops.lighter(ImageChops.lighter(r, g), bl).point(lambda v: 255 if v else 0)
        changed = mask.histogram()[255]
        if target and changed:
            Image.composite(Image.new("RGB", a.size, (255, 0, 200)), a.point(lambda v: v // 3), mask).save(target)
        return round(100 * changed / (a.size[0] * a.size[1]), 3)


def elements(tree):
    """Elements by role, name and occurrence, or by role and position among the unnamed."""
    found, seen = {}, {}
    for s in tree["semantics"]:
        if s["role"] == "Text_Run":
            continue
        base = f'{s["role"]} "{element_name(s)}"'
        seen[base] = seen.get(base, 0) + 1
        found[base if seen[base] == 1 else f"{base} #{seen[base]}"] = s
    return found


def diff_trees(before, after):
    a, b = elements(before), elements(after)
    moved, changed = [], []
    for key in a.keys() & b.keys():
        x, y = a[key], b[key]
        xb, yb = x.get("bounds"), y.get("bounds")
        if xb and yb and any(abs(p - q) > 0.5 for p, q in zip(xb, yb)):
            moved.append({"element": key, "before": xb, "after": yb})
        for field in ("states", "enabled", "actions", "value", "description"):
            if x.get(field) != y.get(field):
                changed.append({"element": key, "field": field, "before": x.get(field), "after": y.get(field)})
    return {"added": sorted(b.keys() - a.keys()), "removed": sorted(a.keys() - b.keys()),
            "moved": sorted(moved, key=lambda m: m["element"]), "changed": sorted(changed, key=lambda c: c["element"])}


def load(path):
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def compare(base, candidate, out):
    os.makedirs(out, exist_ok=True)
    names = lambda d: {n for n in os.listdir(d) if os.path.exists(os.path.join(d, n, "tree.json"))}
    before_ids, after_ids = names(base), names(candidate)
    report = {"only_before": sorted(before_ids - after_ids), "only_after": sorted(after_ids - before_ids), "scenes": {}}
    body = [f"<p>Only before: {report['only_before']}<br>Only after: {report['only_after']}</p>"]
    link = lambda path: html.escape(os.path.relpath(path, out).replace(os.sep, "/"))
    for ident in sorted(before_ids & after_ids):
        one, two = os.path.join(base, ident), os.path.join(candidate, ident)
        difference = os.path.join(out, f"{ident}.diff.png")
        if os.path.exists(difference):
            os.remove(difference)
        entry = {"pixels_changed_percent": pixel_difference(os.path.join(one, "frame.png"),
                                                            os.path.join(two, "frame.png"), difference)}
        a, b = load(os.path.join(one, "tree.json")), load(os.path.join(two, "tree.json"))
        entry.update(diff_trees(a, b))
        ma, mb = metrics(a), metrics(b)
        if ma["focus"] != mb["focus"]:
            entry["focus"] = {"before": ma["focus"], "after": mb["focus"]}
        entry["metrics"] = {k: {"before": count(ma[k]), "after": count(mb[k])}
                            for k in ma if k != "focus" and ma[k] != mb[k]}
        report["scenes"][ident] = entry
        images = [f'<div><p>{title}</p><img src="{link(os.path.join(d, "frame.png"))}" loading="lazy"></div>'
                  for title, d in (("before", one), ("after", two))]
        if os.path.exists(difference):
            images.append(f'<div><p>difference</p><img src="{ident}.diff.png" loading="lazy"></div>')
        body.append(f'<h2>{ident}: {entry["pixels_changed_percent"]}% of pixels</h2>'
                    f'<div class="row">{"".join(images)}</div>'
                    f'<details><summary>tree and metric changes</summary>'
                    f'<pre>{html.escape(json.dumps(entry, indent=1, ensure_ascii=False))}</pre></details>')
    write_json(os.path.join(out, "compare.json"), report)
    page(os.path.join(out, "index.html"), "Punks design comparison", "\n".join(body))
    for ident, entry in report["scenes"].items():
        print(f"{ident:34} pixels {entry['pixels_changed_percent']}%  +{len(entry['added'])} "
              f"-{len(entry['removed'])} moved {len(entry['moved'])} changed {len(entry['changed'])}")
    print(f"-> {os.path.join(out, 'index.html')}")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--scene", default="all", help="all, or names: " + ", ".join(SCENES))
    parser.add_argument("--motion", action="store_true", help="check changes at several moments: " + ", ".join(MOTION))
    parser.add_argument("--matrix", choices=["required", "full"], default="required")
    parser.add_argument("--exe")
    parser.add_argument("--out", help="output folder (default out/design-review)")
    parser.add_argument("--extra", default="", help='more capture options, as in "--scale 2 --contrast increased"')
    parser.add_argument("--label", default="")
    parser.add_argument("--renderer", choices=["sdl-gpu"], help="the previous renderer, for comparison")
    parser.add_argument("--repeat", type=int, default=1, help="2 captures twice and reports differences")
    parser.add_argument("--compare", nargs=2, metavar=("BASE_DIR", "CANDIDATE_DIR"))
    args = parser.parse_args()
    EXTRA.extend(args.extra.split())

    if args.compare:
        base, candidate = map(os.path.abspath, args.compare)
        compare(base, candidate, os.path.abspath(args.out or os.path.join(candidate, "compare")))
        return 0
    scenes = MOTION if args.motion else SCENES
    names = list(scenes) if args.scene == "all" else args.scene.split(",")
    unknown = [n for n in names if n not in scenes]
    if unknown:
        parser.error(f"unknown scene {', '.join(unknown)}")
    exe = os.path.abspath(args.exe) if args.exe else find_exe()
    out = os.path.abspath(args.out or os.path.join(ROOT, "out", "design-review"))
    if args.motion:
        return motion_run(exe, os.path.abspath(args.out or os.path.join(ROOT, "out", "motion-review")), names)
    jobs = [(name, *BASE) for name in names] if args.extra else plan(names, args.matrix)
    results = run(exe, out, jobs, args.label, args.renderer)
    failed = any(r["problem"] for r in results)

    for n in range(2, args.repeat + 1):
        again = os.path.join(out, f"repeat-{n}")
        second = run(exe, again, jobs, args.label, args.renderer)
        failed = failed or any(r["problem"] for r in second)
        differing, expected = [], []
        for r in results:
            paths = [os.path.join(d, r["id"], "frame.png") for d in (out, again)]
            if not all(os.path.exists(p) for p in paths):
                continue
            percent = pixel_difference(*paths)
            if percent is None:
                with open(paths[0], "rb") as a, open(paths[1], "rb") as b:
                    percent = 0 if a.read() == b.read() else "some"
            if percent:
                (expected if r["varies"] else differing).append(f"{r['id']} ({percent}%)")
        print(f"reproducibility run {n}: " + (f"DIFFERS: {', '.join(differing)}" if differing else "all pixels match"))
        if expected:
            print(f"  expected to vary: {', '.join(expected)}")
        failed = failed or bool(differing)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
