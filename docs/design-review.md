# Design review captures

`tools/design_review.py` draws the real app, without a window, in a fixed set of
scenes against a generated sample library. It needs a capture build
(`./tools/build.ps1 -Capture`) and Python 3; Pillow adds the contact sheet and
pixel differences.

```sh
python tools/design_review.py --scene all --out out/before
python tools/design_review.py --scene library,selected --matrix full
python tools/design_review.py --scene all --repeat 2        # reproducibility
python tools/design_review.py --compare out/before out/after
```

Each capture writes `frame.png`, `tree.json` and `metrics.json`; a run adds
`summary.json`, `index.html` and `contact-sheet.png`. A comparison writes
`compare.json` and an `index.html` with before, after and difference images to
`AFTER/compare`. A failed step still writes the frame it failed on; the run
lists it and exits with status 1. At 360 pixels wide a failure can be the
finding: a control that cannot be reached.

`--extra` passes more options to every capture and takes each scene at one size, to
review other conditions: `--extra " --scale 2"`, `--extra " --contrast increased"` or
`--extra " --transparency reduced"` (the space keeps Python from reading an option).

The `required` matrix is every scene at 1100x760, plus library, selected,
similar and filters at 360x720, 800x600, 1920x1080 and 1100x760 with text at 1.5. `full` adds
960x720 and 1280x800.

## In motion

```sh
python tools/design_review.py --motion
```

draws the changes in `MOTION`, most at 0, 50, 100 and 200 ms and at rest, from one run: the similar
sounds opening, closing and turned back midway, a new ranking, Settings, another tab, and a
sound playing. The `search-…` ones are searches by sound that are held up for a time
(`--search-delay`), answered at once, cancelled, replaced by another, refused, or shown with
Reduced Motion. They have a frame every 33 ms and, where ffmpeg is installed, a film,
`motion.mp4`. All of them take about seven minutes; `--scene` picks some.
`out/motion-review/index.html` shows the strips and says in words what moved.
It fails when

- the deck moves, fades or is redrawn in any frame;
- something that cannot be seen still has the focus or can be read by a screen reader;
- a part goes more than 90 px in a sixtieth of a second;
- a change does not come to rest, or the window then still waits for something;
- anything but the playheads, the figures and the lamp changes while a sound plays.

## Scenes

The table in `tools/design_review.py` defines them. Targets are accessible names
and a few stable keys; update the table when a redesign renames one.

| Scene | Shows |
| --- | --- |
| `first-launch` | No folder open |
| `library` | The root of the fixture library |
| `folder` | A folder of drum sounds |
| `selected` | A sound selected, played to its end |
| `playing` | A loop mid-playback (differs between runs) |
| `played` | A loop heard to its middle |
| `search` | Filename search with duplicate names |
| `no-results` | A search that matches nothing |
| `similar-ask` | Search by sound in a folder not indexed yet |
| `similar`, `similar-attack` | Ranked results, overall and by attack, with the map and A beside B |
| `similar-opening`, `similar-closing` | Part of the way to the similar sounds, and back (differs between runs) |
| `similar-reranking` | Rows on their way to their rank by attack (differs between runs) |
| `similar-again` | A second search, from a match of the first |
| `similar-unheard` | The closest match chosen but not played |
| `map-zoomed` | The map zoomed in |
| `map-away-one`, `map-away-both`, `map-pair` | A or B marked at the edge of the map, both, and the two of them fitted |
| `map-picked` | Only what lies near B is listed |
| `lens` | The matches leaning to bright and short, with where B stands |
| `lens-menu` | The lenses that were kept |
| `map-axes`, `map-axis-menu` | The map by brightness and active duration, and the choice of measurements |
| `map-together`, `map-spread` | A and B in one place, and that crowd spread out |
| `sound-view`, `silent-tail`, `silence-skipped` | The sound without its silence, the mark at its end, and the silence skipped |
| `settings` | The settings drawer over the workspace |
| `favorites` | The list of favorites |
| `filters` | A folder narrowed to one range of lengths |
| `filter-chips` | The same with the bar closed |
| `too-long` | Search by sound refused for a 6 s loop |
| `long-names`, `unicode` | Very long and non-Latin file names |
| `audio-unavailable` | `--no-audio` |
| `keyboard` | A focus ring reached by Tab |
| `context-menu` | A row's menu |
| `many-files` | 400 files in a virtual list |

Not available yet, because the app has no such feature: a compact dock.

## Sound and determinism

With `--no-audio` the app cannot load waveforms, so other scenes use the audio
device. A capture sets the volume to zero before anything plays, which is why the
slider reads 0%. Captures use the WebGPU renderer, as the window does;
`--renderer sdl-gpu` draws with the previous one. Images from different machines
or drivers are not comparable.

## Limits of the metrics

- `clipped_text` is text cut by its container outside scrolling lists. Ellipsis
  cannot be detected from the tree; look at the image.
- `overlapping_controls` compares actionable elements that do not contain each
  other. It does not know which one is on top by design.
- Text contrast is not measured: backgrounds with gradients and materials cannot
  be read reliably from the tree.
- `missing_glyphs` reflects the bundled fonts only; a window may fall back to a
  system font.
