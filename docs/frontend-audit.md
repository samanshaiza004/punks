# Frontend audit

How much a developer has to know to change the Punks frontend, ranked by what is
worth fixing first. Line numbers are in `punks-standalone/odin` unless a path says
otherwise. "Verified" means seen in a test or a capture; the rest is from reading
the code.

## 1. Alicorn problems to file upstream

1. **A selected node never leaves the accessibility tree** (verified).
   `runtime/semantics.odin:1626` keeps any entity with `.Selected` or `.Current`
   after its node is gone. Reproduction: describe a button with
   `states={.Selected}`, stop describing it, and look it up by name. It is still
   there, for every later frame. Punks now makes its rows collection items, which
   collection pruning does remove.
2. **`selected_id` keeps a whole list alive** (from the code, not reproduced).
   `semantics.odin:1631-1637` preserves a retiring collection, and its selected
   row, when `selected_id` names a live entity. A list that is replaced by an
   empty-state message would stay. So `results_list` (`library_view.odin:280`)
   passes no `selected_id`, and pins the off-screen selected row by describing it
   as a virtual item each frame. Toggle buttons use `.Checked`
   (`similar_view.odin`, `similar_part_button`) for the same family of reason.
3. **Centred grid cell keeps its first text width** (verified). A `ui.text` with
   `align_x=.Center`, described empty and later with words, stays 0 wide and draws
   nothing. `waveform.odin` works around it by keying the text by its words.
4. **`testui.expect_text` passes for that 0-wide text** (verified), so the
   obvious assertion does not catch problem 3. The test checks `node_info` bounds.
5. **Capture delivers backend wakes only inside `--wait-for`** (verified). A frame
   taken after `--click` shows the state from before the click was answered. When
   nothing new gets an accessible name, the only way found was to wait for a name
   that never appears and use the failure frame. A `--settle` step would fix it.
6. **No way to know about a scrollbar while describing.** The column headings
   need it, so Punks reads it after the frame and describes again
   (`main.odin` `after_frame`, `results_scrollbar_update`). A reserved scrollbar
   gutter option, or a list header slot, would remove both.

## 2. Direct runtime access

`ui` already wraps these, and Punks could use the wrapper with no behavior change:
`tooltip`, `style_color`, `key_string`, `key_u64`, `grid_begin`, `grid_cell`,
`grid_end`, `split_*`, `tab_bar`, `slider_f32`, `button_begin`, `surface_begin`,
`surface_end`, `virtual_list_begin`, and `semantic_describe` in place of
`semantic_description`. This is most of the `alicorn.` call sites (there are about
56 `style_color` and 19 `tooltip` calls). It is mechanical; do it per file as each
is touched, not as one diff that conflicts with everyone.

No `ui` equivalent in this version:

| need | calls | where |
| --- | --- | --- |
| scroll position | `scroll_region_offset`, `_set_offset`, `_state` | `main.odin` `wake`, `results_scrollbar_update` |
| focus and geometry queries | `focused_node`, `node_info`, `node_by_key`, `node_identity_key` | keys, waveform, row menu |
| list semantics | `semantic_collection_*` | `library_view.odin` |
| custom drawing | `gpu_surface_*`, `surface_shape_*` | waveforms, play button |
| style parts and themes | `visual_part_*`, `style_*_register` | rows, `appearance.odin` |

Finding a row from a node means reading its identity key back and searching the
window (`similar_view.odin:79`, `waveform.odin:391`). A per-row pointer or context
callback that carries the app's own key would replace both.

## 3. Tab reorder motion

`punks_tab_reorder_motion` (`library_view.odin:433-507`), five `App` fields and
four invalidations in `application_drag` (`main.odin:700-750`) animate neighbors
out of the way during a drag. `ui.tab_bar` in this version has
`options.layout_continuity` (see "layout continuity" in Alicorn's
`docs/reference.md`). Experiment for #142: pass `items` in the previewed order
during a drag, set `layout_continuity`, and delete all of the above. Unknown: the
drag source's own preview, and whether drop targets stay stable when slots move
under the pointer. Hit targets move at once, so that needs hands-on testing.
Without the preview order, continuity only animates the drop, open and close.

## 4. `library_view.odin` holds everything

About 1000 lines: play button drawing, rows, folder tree, tabs, breadcrumbs,
toolbar, sidebar, results, deck and status line. Proposed split by feature, moves
only, after the redesigns land:

| file | content |
| --- | --- |
| `tabs.odin` | tab strip, reorder motion, `application_drag` |
| `navigation.odin` | breadcrumbs, location and search toolbar, sidebar, folder tree |
| `results.odin` | row, list semantics, headings, row menu, `row_entry` |
| `deck.odin` | play button, deck, plus `audition_layout.odin` |
| `status.odin` | `Audition_View`, error dismissal, status line |
| `library_view.odin` | `render_workspace` only |

`waveform.odin` also holds `punks_pointer`, which does row file-drag and the row
menu; that belongs with the results.

## 5. Sizes computed by hand

- **Deck height** (`audition_layout.odin:15-42`) adds up each band, a
  `spacing_reserve` of 24 or 16 and four gaps, from theme metrics and text scale.
  Adding a row means updating the sum, and nothing fails if you forget except
  clipping. Try `ui.fit_content()` on the deck with fixed-height bands; results
  already take the remaining space. `test_audition_slots_stay_stable_*` will say
  whether anything moves between states.
- **900 px** decides compact layout from the window width
  (`audition_layout.odin:21`, `library_view.odin:656`, `similar_view.odin:143,150`),
  and 600 × text scale hides Find similar (`library_view.odin:911`). The content
  pane is the window minus a resizable sidebar (216 px by default), so a wide
  sidebar gets the wide layout in a narrow pane. Decide from the pane's width, or
  use `ui.adaptive_begin`.

## 6. Experimental calls

`issue248_surface_radial_gradient_set` (`library_view.odin:102`),
`issue248_surface_gradient_set` and `issue248_surface_effect_stack_set`
(`library_view.odin:773,780`) are named after an Alicorn research issue and can
change or vanish. They only shade the deck and play button. A redesign should
either drop them or ask upstream to promote them.

## 7. Invalidations

All remaining `ui.invalidate` calls are from callbacks after which the host does
not describe on its own: tab drag (`main.odin:709,717,738,747`), waveform scroll
(`waveform.odin:452`) and the scrollbar change after a frame (`main.odin`
`after_frame`). None was removed or tested by removal.

## 8. State and behavior left open

- **No waveform without an output device.** Peaks are decoded on a worker that
  needs no device, but the file, peaks and time axis published to the frontend
  all come from `PlaybackEngine` (`crates/punks-core/src/lib.rs:1073`). Core would
  have to keep the auditioned file, its peaks and its duration itself. Until
  then the deck says "No waveform available".
- **The backend's `last_error` clears only on open and play.** `close_similar`,
  `index_sounds` and `switch_tab` in `punks-core/src/lib.rs` should set
  `last_error = None`; the frontend's `dismissed_error` (`audition_layout.odin`)
  could then be deleted.
- **`error_file` is inferred** in `punks-caliber` from the decoder's error text.
  Core knowing which file failed would be sturdier.
- **Return never presses a focused button** (`main.odin`, `keys`, `.Return`): it
  is consumed to enter the selection, so a keyboard user who Tabs to Stop or Open
  folder can only use Space, and Space is playback. Keyboard users therefore
  cannot press those buttons at all. Return should fall through unless the
  results list or nothing has focus.
- Rows offer assistive technology `Press` only while realized. The off-screen
  selected row has no reveal action, because nothing drains
  `semantic_request_pop`.
