package main

import "core:fmt"
import "core:strings"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Search by sound: the reference strip above the results, the command that
// starts a search, and the row menu that offers it. The backend owns the search
// itself; app.state.similar is what it last published.

SIMILAR_WAVEFORM_WIDTH :: 168

COMMAND_FIND_SIMILAR :: alicorn.Action_ID(0x504B0001)
COMMAND_PLAY_ROW :: alicorn.Action_ID(0x504B0002)
COMMAND_FAVORITE :: alicorn.Action_ID(0x504B0003)
COMMAND_BACK :: alicorn.Action_ID(0x504B0004)
COMMAND_FORWARD :: alicorn.Action_ID(0x504B0005)
COMMAND_PLAY_REFERENCE :: alicorn.Action_ID(0x504B0006)
COMMAND_PLAY_MATCH :: alicorn.Action_ID(0x504B0007)
COMMAND_USE_MATCH :: alicorn.Action_ID(0x504B0008)
COMMAND_SETTINGS :: alicorn.Action_ID(0x504B0009)
COMMAND_SEARCH :: alicorn.Action_ID(0x504B000A)
COMMAND_REVEAL :: alicorn.Action_ID(0x504B000B)
COMMAND_COPY_PATH :: alicorn.Action_ID(0x504B000C)
COMMAND_PIN :: alicorn.Action_ID(0x504B000D)
COMMAND_ZOOM_IN :: alicorn.Action_ID(0x504B000E)
COMMAND_ZOOM_OUT :: alicorn.Action_ID(0x504B000F)
COMMAND_ZOOM_FIT :: alicorn.Action_ID(0x504B0010)
COMMAND_RANGE_START :: alicorn.Action_ID(0x504B0011)
COMMAND_RANGE_END :: alicorn.Action_ID(0x504B0012)
COMMAND_RANGE_CLEAR :: alicorn.Action_ID(0x504B0013)
COMMAND_ZOOM_PAIR :: alicorn.Action_ID(0x504B0014)
COMMAND_NEAR :: alicorn.Action_ID(0x504B0015)
COMMAND_LENS :: alicorn.Action_ID(0x504B0016)
COMMAND_AXIS :: 0x504B0020 // and the measurements after it

similar_strokes := [][]alicorn.Binding_Key{{{key=.S}}}
favorite_strokes := [][]alicorn.Binding_Key{{{key=.F}}}
back_strokes := [][]alicorn.Binding_Key{{{key=.Left, modifiers={.Alt}}}}
forward_strokes := [][]alicorn.Binding_Key{{{key=.Right, modifiers={.Alt}}}}
reference_strokes := [][]alicorn.Binding_Key{{{key=.A}}}
match_strokes := [][]alicorn.Binding_Key{{{key=.B}}}
near_strokes := [][]alicorn.Binding_Key{{{key=.N}}}
lens_strokes := [][]alicorn.Binding_Key{{{key=.L}}}
use_strokes := [][]alicorn.Binding_Key{{{key=.R}}}
settings_strokes := [][]alicorn.Binding_Key{{{key=.Comma, modifiers={.Primary}}}}
search_strokes := [][]alicorn.Binding_Key{{{key=.F, modifiers={.Primary}}}}

pin_strokes := [][]alicorn.Binding_Key{{{key=.P, modifiers={.Primary, .Shift}}}}
zoom_in_strokes := [][]alicorn.Binding_Key{{{key=.Equal}}}
zoom_plus_strokes := [][]alicorn.Binding_Key{{{key=.Equal, modifiers={.Shift}}}}
zoom_out_strokes := [][]alicorn.Binding_Key{{{key=.Minus}}}
zoom_fit_strokes := [][]alicorn.Binding_Key{{{key=.Zero}}}
zoom_pair_strokes := [][]alicorn.Binding_Key{{{key=.F, modifiers={.Shift}}}}
range_start_strokes := [][]alicorn.Binding_Key{{{key=.Left_Bracket}}}
range_end_strokes := [][]alicorn.Binding_Key{{{key=.Right_Bracket}}}
range_clear_strokes := [][]alicorn.Binding_Key{{{key=.Backslash}}}

bindings_init :: proc(app: ^App) {
	app.bindings = {
		{command=COMMAND_FIND_SIMILAR, strokes=similar_strokes, scope="Global", description="Find similar sounds"},
		{command=COMMAND_FAVORITE, strokes=favorite_strokes, scope="Global", description="Add to or remove from favorites"},
		{command=COMMAND_PLAY_REFERENCE, strokes=reference_strokes, scope="Global", description="Listen to A"},
		{command=COMMAND_PLAY_MATCH, strokes=match_strokes, scope="Global", description="Listen to B"},
		{command=COMMAND_USE_MATCH, strokes=use_strokes, scope="Global", description="Use B as the reference"},
		{command=COMMAND_NEAR, strokes=near_strokes, scope="Global", description="List only what lies near B on the map"},
		{command=COMMAND_LENS, strokes=lens_strokes, scope="Global", description="Prefer some of the matches"},
		{command=COMMAND_ZOOM_IN, strokes=zoom_in_strokes, scope="Global", description="Zoom in"},
		{command=COMMAND_ZOOM_IN, strokes=zoom_plus_strokes, scope="Global", description="Zoom in"},
		{command=COMMAND_ZOOM_OUT, strokes=zoom_out_strokes, scope="Global", description="Zoom out"},
		{command=COMMAND_ZOOM_FIT, strokes=zoom_fit_strokes, scope="Global", description="Show everything"},
		{command=COMMAND_ZOOM_PAIR, strokes=zoom_pair_strokes, scope="Global", description="Show A and B on the map"},
		{command=COMMAND_RANGE_START, strokes=range_start_strokes, scope="Global", description="Select from the playhead"},
		{command=COMMAND_RANGE_END, strokes=range_end_strokes, scope="Global", description="Select up to the playhead"},
		{command=COMMAND_RANGE_CLEAR, strokes=range_clear_strokes, scope="Global", description="Select nothing"},
		{command=COMMAND_BACK, strokes=back_strokes, scope="Global", description="Back"},
		{command=COMMAND_FORWARD, strokes=forward_strokes, scope="Global", description="Forward"},
		{command=COMMAND_SETTINGS, strokes=settings_strokes, scope="Global", preempt_text=true, description="Settings"},
		{command=COMMAND_PIN, strokes=pin_strokes, scope="Global", preempt_text=true, description="Always on top"},
		{command=COMMAND_SEARCH, strokes=search_strokes, scope="Global", description="Search names"},
	}
}

// A bare letter only runs a command by taking precedence over text, so it must
// not while the search field has the keyboard. Reading the focus while
// describing makes a change of focus describe again, which keeps this current.
bindings_update :: proc(app: ^App, rt: ^alicorn.Runtime) {
	preempt := app.search_node == 0 || alicorn.focused_node(rt) != app.search_node
	for &binding in app.bindings[:LETTER_BINDINGS] { binding.preempt_text = preempt }
}

// The first bindings are keys that also type.
LETTER_BINDINGS :: 15

similar_open :: proc(app: ^App) -> bool { return len(app.state.similar.status) > 0 }

// audition_path is the sound in the deck: the one with a waveform if there is
// one, since a dropped file is not in the listing.
audition_path :: proc(app: ^App) -> string {
	if len(app.state.waveform_file) > 0 && waveform_ready(app) { return app.state.waveform_file }
	if !app.state.selected.directory { return app.state.selected.path }
	return ""
}

// exploring_wanted is whether similar sounds are what the person last asked for.
// The backend may not have answered yet, and a second press in that time must
// turn the first one back rather than repeat it.
exploring_wanted :: proc(app: ^App) -> bool {
	if app.explore_request > app.state.last_request_id { return app.explore_wanted }
	return similar_open(app)
}

@(private="file")
explore_send :: proc(app: ^App, command: Command, wanted: bool) {
	app.next_diagnostic_request_id += 1
	c := command
	c.request_id = app.next_diagnostic_request_id
	app.explore_wanted, app.explore_request = wanted, c.request_id
	send(app, c)
}

close_similar :: proc(app: ^App) { explore_send(app, Command{op="close_similar"}, false) }

// toggle_similar goes to the sounds like this one, or back from them.
toggle_similar :: proc(app: ^App) {
	if exploring_wanted(app) {
		close_similar(app)
	} else if can_find_similar(app) {
		// The selected row is what the person is looking at; the deck may still
		// be loading it.
		path := app.state.selected.path
		if len(path) == 0 || app.state.selected.directory { path = audition_path(app) }
		find_similar(app, path)
	}
}

// use_match searches on from the chosen match. Back returns to this reference.
use_match :: proc(app: ^App) {
	b := app.state.selected
	if !app.state.similar.listed || len(b.path) == 0 || b.path == app.state.similar.reference { return }
	find_similar(app, b.path)
}

can_find_similar :: proc(app: ^App) -> bool {
	return len(app.state.directory) > 0 && len(audition_path(app)) > 0
}

find_similar :: proc(app: ^App, path: string) {
	if len(path) == 0 { return }
	part := app.state.similar.part if similar_open(app) else "all"
	explore_send(app, Command{op="find_similar", path=path, part=part}, true)
}

// go_through_history moves through the references of a search by sound, and
// from the first of them back to the library; or through folders where there is
// no such search.
go_through_history :: proc(app: ^App, forward: bool) {
	if app.state.similar.listed {
		if !forward && !app.state.similar.can_go_back {
			close_similar(app)
		} else {
			send(app, Command{op="similar_forward" if forward else "similar_back"})
		}
	} else {
		send(app, Command{op="forward" if forward else "back"})
	}
}

on_command :: proc(app: ^App, window: ui.Application_Context, command: alicorn.Action_ID) {
	switch command {
	case COMMAND_FIND_SIMILAR:
		toggle_similar(app)
	case COMMAND_FAVORITE:
		selected := app.state.selected
		if len(selected.path) > 0 && !selected.directory {
			send(app, Command{op="favorite", path=selected.path, after=!selected.favorite})
		}
	case COMMAND_BACK: go_through_history(app, false)
	case COMMAND_FORWARD: go_through_history(app, true)
	case COMMAND_PLAY_REFERENCE:
		if app.state.similar.listed { send(app, Command{op="play_file", path=app.state.similar.reference}) }
	case COMMAND_PLAY_MATCH:
		if app.state.similar.listed && len(app.state.selected.path) > 0 { send(app, Command{op="play_file", path=app.state.selected.path}) }
	case COMMAND_USE_MATCH: use_match(app)
	case COMMAND_NEAR: pick_near(app, ui.runtime_of(window), app.state.selected.path)
	case COMMAND_LENS:
		lens_toggle(app)
		ui.invalidate(window, "the lens opened or closed")
	case COMMAND_SETTINGS:
		settings_toggle(app, ui.runtime_of(window), from_keyboard=true)
		ui.invalidate(window, "the settings opened or closed")
	case COMMAND_PIN:
		pin_toggle(app)
		ui.invalidate(window, "always on top was asked for")
	case COMMAND_ZOOM_IN, COMMAND_ZOOM_OUT, COMMAND_ZOOM_FIT:
		zoom_step(app, 1 if command == COMMAND_ZOOM_IN else -1 if command == COMMAND_ZOOM_OUT else 0)
		ui.invalidate(window, "the zoom changed")
	case COMMAND_ZOOM_PAIR:
		if size, shown := map_size(app, ui.runtime_of(window)); shown {
			map_frame_pair(app, size)
			ui.invalidate(window, "the map went to A and B")
		}
	case COMMAND_RANGE_START, COMMAND_RANGE_END, COMMAND_RANGE_CLEAR:
		range_command(app, command)
		ui.invalidate(window, "another part is selected")
	case COMMAND_SEARCH: _ = alicorn.focus(ui.runtime_of(window), app.search_node)
	}
}

// open_row_menu opens the menu of a sound's row.
open_row_menu :: proc(app: ^App, window: ui.Application_Context, node: alicorn.Node_ID, position: [2]f32) -> bool {
	entry, found := row_entry(app, ui.runtime_of(window), node)
	if !found || entry.directory || len(entry.path) == 0 { return false }
	delete(app.menu_path)
	app.menu_path = strings.clone(entry.path)
	app.menu_favorite = entry.favorite
	app.menu_axis = 0
	return ui.open_context_menu(window, position, node)
}

render_overlays :: proc(app: ^App, ctx: ^ui.UI) {
	if app.menu_axis == MENU_LENS { lens_menu(app, ctx); return }
	if app.menu_axis > 0 { map_axis_menu(app, ctx); return }
	if menu, open := ui.context_menu_begin(ctx, "sound-row-menu"); open {
		exploring := app.state.similar.listed
		ui.context_menu_item(ctx, COMMAND_FIND_SIMILAR, "Use as reference" if exploring else "Find similar")
		if exploring && app.workspace.map_fits { ui.context_menu_item(ctx, COMMAND_NEAR, "List only what is near it") }
		ui.context_menu_item(ctx, COMMAND_PLAY_ROW, "Play")
		ui.context_menu_item(ctx, COMMAND_FAVORITE, "Remove from favorites" if app.menu_favorite else "Add to favorites")
		if exploring || app.state.favorites_listed || len(app.state.query) > 0 {
			ui.context_menu_item(ctx, COMMAND_REVEAL, "Show in its folder")
		}
		ui.context_menu_item(ctx, COMMAND_COPY_PATH, "Copy path")
		switch ui.context_menu_end(ctx, menu) {
		case COMMAND_FIND_SIMILAR:
			find_similar(app, app.menu_path)
		case COMMAND_NEAR:
			pick_near(app, ctx.runtime, app.menu_path)
		case COMMAND_PLAY_ROW:
			send(app, Command{op="play_file", path=app.menu_path})
		case COMMAND_FAVORITE:
			send(app, Command{op="favorite", path=app.menu_path, after=!app.menu_favorite})
		case COMMAND_REVEAL:
			reveal(app, app.menu_path)
		case COMMAND_COPY_PATH:
			_ = ui.clipboard_set(ctx, path_plain(app.menu_path))
		}
	}
}

// reveal opens the folder a sound is in, with its row in view.
reveal :: proc(app: ^App, path: string) {
	if len(path) == 0 { return }
	send(app, Command{op="reveal", path=path})
	app.keyboard_selection = true
}

folder_label :: proc(path: string) -> string {
	name := path_basename(strings.trim_right(path, `/\`))
	return name if len(name) > 0 else path
}

// similar_busy is whether something is being done for the search, also after its
// results are listed.
similar_busy :: proc(app: ^App) -> bool {
	similar := app.state.similar
	return len(similar.stage) > 0 || similar.status == "not_indexed" && app.state.indexing.active
}

// similar_waiting is whether there is nothing to list yet.
similar_waiting :: proc(app: ^App) -> bool {
	similar := app.state.similar
	return similar.listed && similar.status != "ready" && similar.found == 0
}

// similar_message says what the search is doing or needs, if it has no results
// to speak for it. It counts only what the backend has counted.
similar_message :: proc(app: ^App) -> string {
	similar := app.state.similar
	indexing := app.state.indexing
	switch similar.stage {
	case "finding": return "Finding similar sounds…"
	case "opening": return "Opening library…"
	case "measuring": return fmt.tprintf("Analyzing sounds · %s / %s", grouped(similar.measured), grouped(similar.missing))
	}
	switch similar.status {
	case "failed":
		return similar.message
	case "not_indexed":
		if indexing.active {
			if indexing.total == 0 { return "Listing sounds…" }
			return fmt.tprintf("Analyzing sounds · %s / %s", grouped(indexing.done), grouped(indexing.total))
		}
		return "Not indexed yet. Covers sounds up to 4 seconds."
	}
	return ""
}

// similar_progress is how much of what is counted is done.
similar_progress :: proc(app: ^App) -> (share: f32, counted: bool) {
	similar, indexing := app.state.similar, app.state.indexing
	if similar.stage == "measuring" && similar.missing > 0 { return f32(similar.measured)/f32(similar.missing), true }
	if similar.status == "not_indexed" && indexing.active && indexing.total > 0 { return f32(indexing.done)/f32(indexing.total), true }
	return
}

STATE_WIDTH :: 300

// similar_state_height is that of the words with the key under them.
similar_state_height :: proc(scale: f32) -> f32 { return (SIZE_CONTROL*1.5+32)*scale+10 }

// render_similar_state says in the middle of things why there is nothing there yet,
// and offers what there is to do about it.
render_similar_state :: proc(app: ^App, ctx: ^ui.UI, width: f32) {
	similar := app.state.similar
	scale := text_scale(ctx.runtime)
	message := similar_message(app)
	if len(message) == 0 && similar.found == 0 { message = "No similar sounds here" }
	// The count of the matches says this one already.
	if len(message) == 0 || similar.stage == "finding" { return }
	asking := similar.status == "not_indexed" && !app.state.indexing.active
	if ui.column(ctx, key="similar-state", width=width, gap=10, align=.Center) {
		// A search that is answered in a moment is not worth words.
		wait := 180*time.Millisecond if similar.status == "searching" else 0
		_ = ui.motion_presence(ctx, ui.current_container(ctx), {0, 4}, delay=wait)
		if ui.row(ctx, key="similar-state-words", width=width, height=SIZE_CONTROL*scale*1.5, justify=.Center, align=.Center, clip=true) {
			_ = ui.semantic_live_region(ctx, .Polite)
			_ = say(ctx, .Row, message, "similar-state-message", color=DANGER if similar.status == "failed" else INK_2)
			_ = alicorn.tooltip(ctx, message)
		}
		if share, counted := similar_progress(app); counted {
			done := clamp(share, 0.01, 0.99)
			if ui.row(ctx, key="similar-progress", width=min(width, 180*scale), height=3) {
				if ui.panel(ctx, key="similar-progress-done", height=3, grow=done, fill=ui.rgb(REF)) {}
				if ui.panel(ctx, key="similar-progress-left", height=3, grow=1-done, fill=ui.rgb(RULE)) {}
			}
		}
		if asking {
			if key_button(app, ctx, "Index sounds", "similar-index", 112*scale, 32*scale, {label="Index sounds", tip=fmt.tprintf("Analyze the sounds in %s once. Your files are not changed; the index is kept in a .punks folder.", similar.library)}) {
				send(app, Command{op="index_sounds"})
				// The key goes away, and the arrows should audition what is found.
				_ = alicorn.focus(ctx.runtime, app.list_node)
			}
		}
	}
}

// The strip speaks for the reference where the window is too narrow for the
// comparison.
render_similar_strip :: proc(app: ^App, ctx: ^ui.UI) {
	similar := app.state.similar
	if !similar.listed || app.workspace.map_fits { return }
	scale := text_scale(ctx.runtime)
	line := max(36, 38*scale)
	if ui.panel(ctx, key="similar-strip", height=line+2*SIMILAR_PADDING, padding=SIMILAR_PADDING, gap=DECK_GAP, clip=true,
		fill=ui.rgb(BODY), label="Similar sounds") {
		if ui.row(ctx, key="similar-strip-row", height=line, gap=10, align=.Center, clip=true) {
			badge(ctx, "A", "similar-reference-badge", REF, scale*1.3)
			if key_button(app, ctx, "Play reference", "similar-play", 36, 32, {glyph=.Play, tip="Play the sound you searched with"}) {
				send(app, Command{op="play_file", path=similar.reference})
			}
			if main_width(app) >= 440 { similar_waveform(app, ctx, line) }
			similar_text(app, ctx, line)
		}
	}
	rule(ctx, "similar-rule")
}

SIMILAR_PADDING :: 10

// The strip appears from a little above. Only the parts that take no input can.
similar_reveal :: proc(ctx: ^ui.UI, node: alicorn.Node_ID) {
	_ = ui.motion(ctx, node, ui.Motion_Target{opacity=1, has_opacity=true, has_translation=true}, .Reveal,
		reveal_offset={0, -6})
}

similar_waveform :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	if app.state.similar.waveform.id == 0 { return }
	if c := ui.canvas(ctx, "similar-waveform", width=SIMILAR_WAVEFORM_WIDTH, height=height); c.open {
		ui.rectangle(&c, {0, 0, 1, 1}, ui.rgb(PAPER))
		ui.canvas_inset_push(&c, 4, 3)
		ui.canvas_waveform(&c, app.reference.peaks, 0, 1, ui.rgb(WAVE), 1.25)
		ui.canvas_inset_pop(&c)
	}
}

similar_text :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	similar := app.state.similar
	if node := alicorn.container_begin(ctx, .Container, key="similar-text",
		style=ui.layout_style(.Column, height=height, grow=1, gap=2, justify=.Center, clip=true)); node != 0 {
		similar_reveal(ctx, node)
		name := path_basename(similar.reference)
		// A narrow strip has room for the name only; the A says what it is.
		if main_width(app) >= 560*text_scale(ctx.runtime) { name = fmt.tprintf("Sounds like %s", name) }
		_ = say(ctx, .Row, name, "similar-reference", width=-1, weight=700)
		_ = alicorn.tooltip(ctx, similar.reference)
		note := fmt.tprintf("Closest first, from %s", folder_label(similar.library))
		_ = say(ctx, .Note, note, "similar-strip-message", color=INK_2)
		_ = alicorn.tooltip(ctx, note)
		alicorn.container_end(ctx)
	}
}

// Which part of the sound to match.
similar_choices :: proc(app: ^App, ctx: ^ui.UI, scale: f32) {
	similar := app.state.similar
	if similar.status == "not_indexed" || similar.status == "failed" { return }
	keys := [?]Segment{
		{label="Overall", key="all", tip="Match the whole sound"},
		{label="Attack", key="attack", tip="Match only how it starts"},
		{label="Tail", key="tail", tip="Match only how it fades"},
	}
	for &k in keys { k.held = similar.part == k.key }
	if pressed, _, ok := segments(app, ctx, "similar-parts-group", keys[:], 66*scale, GROUP_KEY_HEIGHT*scale, .Choice); ok {
		// The backend keeps the reference when no path is given.
		send(app, Command{op="find_similar", part=keys[pressed].key})
	}
}
