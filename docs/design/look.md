# The look of Punks

A recorder at night: near-black surfaces, off-white ink, mint for recorded
sound, and one orange for what is chosen or playing. One window holds two
workspaces over one listening deck, which never moves.

## Workspaces

- **Library.** Favorites and folders beside a table of sounds.
- **Similar sounds.** The ranked matches, a map that places each one by how
  sharply it starts and how long it fades, and A (the sound searched with) beside
  B (the chosen match) on one time scale.

Opening a search folds the sidebar, narrows the table, uncovers the map and
slides the comparison in, over 200 ms. Every width follows from one number in
`transition.odin`, so it can turn back from wherever it is. Contents keep their
final width while a pane covers them, so nothing wraps on the way. Alicorn's
reduced motion setting makes the change at once. Escape goes back to the folder
with its search, selection and scroll position. Playback carries on throughout.

The Filters key opens a bar of lengths and kinds of file under the toolbar. It stays
lit while a filter is set, with the bar open or closed.

Find similar on B makes B the next A. Back and Forward walk through these
searches, and through folders in the library.

## Palette

Contrast is on body / paper / key. `test_palette_contrast` checks the constants
in `appearance.odin`.

| Color | Value | Use | Contrast |
| --- | --- | --- | --- |
| Body, paper, key | 141517, 0C0D0E, 202224 | chassis, lists and waveforms, keys | |
| Ink | ECEBE6 | text, reference A | 15.3 / 16.3 / 13.4 |
| Ink 2 | A6A8AA | metadata, labels | 7.7 / 8.2 / 6.7 |
| Orange | FF6A2B | selection, playing, playhead, B | 6.4 / 6.8 / 5.6 |
| On orange | 160803 | text on orange | 6.9 on orange |
| Mint | 9FFFC0 | recorded sound | 15.3 / 16.2 / 13.3 |
| Edge | 73777C | control boundaries | 4.1 / 4.3 / 3.5 |
| Disabled, rule | 5E6165, 2C2F32 | disabled keys, dividers only | low by intent |

A and B are always lettered as well as colored. Focus is a white ring.

## Sizes

Identity 22, sample name 18, time 17, row 14.5, folders 13.5, control 13,
metadata 12, labels 11. Rows are 30, title 40, status 22, sidebar 200. Figures use
the mono face.

Below 720 wide the sidebar goes. Below 1000 the comparison moves under the map,
and where the map has no room the matches stay a plain list. Checked at 360x720,
800x600, 1100x760, 1920x1080 and with text at 1.5.

## Limits

- The map is for the pointer. The list beside it has the same sounds for the
  keyboard and for assistive technology.
- Sounds that measure alike lie on top of each other; those with no room for a
  small waveform are drawn as dots.
- Sounds cannot be dragged out of the map, only out of the list.
- CJK names show missing-glyph boxes in captures: the bundled fonts do not cover
  them.
- The dark title bar is Windows only.
