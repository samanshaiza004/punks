# The look of Punks

A recorder at night: near-black surfaces, off-white ink, mint for recorded
sound, and one orange for what is playing or comes next. One window holds two
workspaces between one toolbar and one listening deck, which never move.

## Workspaces

- **Library.** Favorites and folders beside a table of sounds.
- **Similar sounds.** The ranked matches, a map that places each one by how
  sharply it starts and how long it fades, and A (the sound searched with) beside
  B (the chosen match) on one time scale.

Opening a search folds the sidebar, narrows the table, uncovers the map and
slides the comparison in, over 200 ms. Every width follows from one number in
`transition.odin`, so it can turn back from wherever it is. Contents keep their
final width while a pane covers them, so nothing wraps on the way. Alicorn's
reduced motion setting makes the change at once. Playback carries on throughout.

Find similar is one key with two states. In the similar sounds it reads Back to
library, in the same place and size, and a press before the change is over turns it
round. S does the same, and Escape goes back. The folder returns with its search,
filters, selection, scroll position and focused row.

Rows that stay move first; a row that comes in appears once they have cleared the
way, so names never cross.

The Filters key opens a bar of lengths and kinds of file under the toolbar. It stays
lit while a filter is set, with the bar open or closed. While the bar is closed, each
filter in use has a chip that drops it.

Use B as reference (R) makes B the next A. Back and Forward walk through these
references, and through folders in the library. Back from the first reference leads
to the library, as does the folder's name in the location.

The closest match is chosen, not played, when a search opens. A and B play the two
sides. The map fits all but the most extreme matches; those stand at its edge with an
arrow. The wheel zooms at the pointer, dragging the ground moves the map, and Fit undoes
both. A sound is played when the press on it ends, because it may be dragged out. A
row and its place on the map light up together.

The key on each axis names what it measures and offers the others: attack, tail,
active duration, brightness and low end. Only measurements with a definition that is
tested against made sounds are there; pitch and noisiness are not. Up is always more.
No sound lies under the keys or the axis texts, except where the map is low.

A and B are never moved apart. Where their markers overlap both rings stay whole,
with the names on opposite sides; in one place they are one marker with two rings,
the outer one B's. A name that finds no room beside its marker has a line to it.

On trial, and off until chosen in Settings: resting on sounds that lie on top of each
other spreads them in rings, closest matches inside, with lines to their true places.
Nothing moves while it is open, and leaving it puts them back.

Durations have two names. Active duration is how long a sound sounds, and is what
the ranked list and the map show; file duration includes the silence.

## Settings

The gear at the right end of the tabs, or Ctrl+comma, slides a drawer over the
workspace. The tabs and the deck stay in reach, and every change applies at once.
Escape, the gear, or a press beside the drawer closes it. It holds only settings that
do something.

## Vocabulary

`styles.odin` holds what the interface is made of. `voices` is the table of text styles
and `say` writes in one. A key has one of six looks (`SOLID`, `LIT`, `SOFT`, `MARK`,
`ROW`, `LINK`), and the ways to A and B on the map have two. Each is a `ui.button_look`
whose recipe starts from `base_recipe` and holds all its states. `kit_looks` changes the
rows of the folder tree, which bring their own. `segments` is a control made of keys that
share an outline, and `link_begin` opens a row that leads somewhere.

Effects are few, and each was compared with a flat version first: the ends of a zoomed
waveform fade where the sound goes on, the heard part is tinted most at the playhead, a
faint light marks A on the map, the line from A to B takes the color of each, and the
settings cast a shadow. With increased contrast or reduced transparency all are flat.
A waveform colored by amplitude was tried and dropped: quiet sounds became dim.

## Palette

Contrast is on body / paper / key. `test_palette_contrast` checks the constants
in `appearance.odin`.

| Color | Value | Use | Contrast |
| --- | --- | --- | --- |
| Body, paper, key | 141517, 0C0D0E, 202224 | chassis, lists and waveforms, keys | |
| Ink | ECEBE6 | text, reference A | 15.3 / 16.3 / 13.4 |
| Ink 2 | A6A8AA | metadata, labels | 7.7 / 8.2 / 6.7 |
| Orange | FF6A2B | playing, playhead, main keys, open tab, B | 6.4 / 6.8 / 5.6 |
| Chosen row | 2E1A12, 14 % orange on paper | under white, with an orange edge | |
| On orange | 160803 | text on orange | 6.9 on orange |
| Mint | 9FFFC0 | recorded sound | 15.3 / 16.2 / 13.3 |
| Edge | 73777C | control boundaries | 4.1 / 4.3 / 3.5 |
| Disabled, rule | 5E6165, 2C2F32 | disabled keys, dividers only | low by intent |

A and B are always lettered as well as colored. Focus is a white ring.

## Sizes

Identity 22, sample name 18, time 17, row 14.5, folders 13.5, control 13,
metadata 12, labels 11. Rows are 34 (28 compact, 44 spacious), title 40, status 22,
sidebar 200, settings 380. Figures use
the mono face.

Below 720 wide the sidebar goes. Below 1000 the comparison moves under the map,
and where the map has no room the matches stay a plain list. Checked at 360x720,
800x600, 1100x760, 1920x1080 and with text at 1.5.

## Limits

- The map can be used by keyboard: Tab goes to it, and the arrows then go to the
  sound that lies that way. The list beside it has the same sounds, by rank, for the
  keyboard and for assistive technology.
- Sounds that measure alike lie on top of each other; those with no room for a
  small waveform are drawn as dots.
- Files are dragged out on Windows only, and always whole.
- CJK names show missing-glyph boxes in captures: the bundled fonts do not cover
  them.
- The dark title bar is Windows only.
