package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Search by sound: the reference strip above the results, the command that
// starts a search, and the row menu that offers it. The backend owns the search
// itself; app.state.similar is what it last published.

SIMILAR_STRIP_HEIGHT :: 58
SIMILAR_WAVEFORM_WIDTH :: 150
SIMILAR_MAX_BARS :: 256

COMMAND_FIND_SIMILAR :: alicorn.Action_ID(0x504B0001)
COMMAND_PLAY_ROW :: alicorn.Action_ID(0x504B0002)

punks_binding_strokes := [][]alicorn.Binding_Key{{{key=.S}}}

bindings_init :: proc(app: ^App) {
	app.bindings[0] = {command=COMMAND_FIND_SIMILAR, strokes=punks_binding_strokes, scope="Global", description="Find similar sounds"}
}

// A bare letter only runs a command by taking precedence over text, so it must
// not while the search field has the keyboard. Reading the focus while
// describing makes a change of focus describe again, which keeps this current.
bindings_update :: proc(app: ^App, rt: ^alicorn.Runtime) {
	app.bindings[0].preempt_text = app.search_node == 0 || alicorn.focused_node(rt) != app.search_node
}

Similar_Waveform :: struct {
	node: alicorn.Node_ID,
	drawn: Resource,
	width, height: f32,
	accent, background: alicorn.Color,
	drawn_accent: alicorn.Color,
}

similar_open :: proc(app: ^App) -> bool { return len(app.state.similar.status) > 0 }

// audition_path is the sound in the deck: the one with a waveform if there is
// one, since a dropped file is not in the listing.
audition_path :: proc(app: ^App) -> string {
	if len(app.state.waveform_file) > 0 && waveform_ready(app) { return app.state.waveform_file }
	if !app.state.selected.directory { return app.state.selected.path }
	return ""
}

can_find_similar :: proc(app: ^App) -> bool {
	return len(app.state.directory) > 0 && len(audition_path(app)) > 0
}

find_similar :: proc(app: ^App, path: string) {
	if len(path) == 0 { return }
	part := app.state.similar.part if similar_open(app) else "all"
	send(app, Command{op="find_similar", path=path, part=part})
}

on_command :: proc(app: ^App, _window: ui.Application_Context, command: alicorn.Action_ID) {
	if command == COMMAND_FIND_SIMILAR && can_find_similar(app) {
		// The selected row is what the person is looking at; the deck may still
		// be loading it.
		path := app.state.selected.path
		if len(path) == 0 || app.state.selected.directory { path = audition_path(app) }
		find_similar(app, path)
	}
}

// open_row_menu opens the menu of a sound's row.
open_row_menu :: proc(app: ^App, window: ui.Application_Context, node: alicorn.Node_ID, position: [2]f32) -> bool {
	entry, found := row_entry(app, ui.runtime_of(window), node)
	if !found || entry.directory || len(entry.path) == 0 { return false }
	delete(app.menu_path)
	app.menu_path = strings.clone(entry.path)
	return ui.open_context_menu(window, position, node)
}

row_entry :: proc(app: ^App, rt: ^alicorn.Runtime, node: alicorn.Node_ID) -> (entry: Entry, found: bool) {
	key, key_ok := alicorn.node_identity_key(rt, node)
	if !key_ok { return }
	id, is_string := key.(string)
	if !is_string { return }
	for row in app.window.entries {
		if row.id == id { return row, true }
	}
	return
}

render_overlays :: proc(app: ^App, ctx: ^ui.UI) {
	if menu, open := ui.context_menu_begin(ctx, "sound-row-menu"); open {
		ui.context_menu_item(ctx, COMMAND_FIND_SIMILAR, "Find similar")
		ui.context_menu_item(ctx, COMMAND_PLAY_ROW, "Play")
		switch ui.context_menu_end(ctx, menu) {
		case COMMAND_FIND_SIMILAR:
			find_similar(app, app.menu_path)
		case COMMAND_PLAY_ROW:
			send(app, Command{op="play_file", path=app.menu_path})
		}
	}
}

folder_label :: proc(path: string) -> string {
	name := path_basename(strings.trim_right(path, `/\`))
	return name if len(name) > 0 else path
}

// similar_message says what the search is doing or needs, if it has no results
// to speak for it.
similar_message :: proc(app: ^App) -> string {
	similar := app.state.similar
	indexing := app.state.indexing
	switch similar.status {
	case "searching":
		return "Searching…"
	case "failed":
		return similar.message
	case "not_indexed":
		if indexing.active {
			if indexing.total == 0 { return "Listing sounds…" }
			return fmt.tprintf("Indexing %d / %d. Results appear when it is done.", indexing.done, indexing.total)
		}
		return "Not indexed yet. Covers sounds up to 4 seconds."
	}
	return ""
}

render_similar :: proc(app: ^App, ctx: ^ui.UI) {
	app.similar_waveform.node = 0
	if !similar_open(app) { return }
	similar := app.state.similar
	muted := alicorn.style_color(ctx, .Muted_Text)
	app.similar_waveform.accent = punks_style_color(ctx, app.style_roles.waveform_peak, alicorn.style_color(ctx, .Accent))
	app.similar_waveform.background = punks_style_color(ctx, app.style_roles.waveform_quiet, alicorn.style_color(ctx, .Editor_Background))
	if ui.panel(ctx, key="similar-strip", height=SIMILAR_STRIP_HEIGHT, padding=8, clip=true, radius=5,
		stroke=ui.border(1, alicorn.style_color(ctx, .Border)), label="Similar sounds", material=alicorn.MATERIAL_FLAT) {
		if ui.row(ctx, key="similar-strip-row", height=SIMILAR_STRIP_HEIGHT-16, gap=8, align=.Center, clip=true) {
			if ui.button(ctx, "Play", key="similar-play", width=52, height=32, variant=.Quiet) {
				send(app, Command{op="play_file", path=similar.reference})
			}
			_ = alicorn.semantic_description(ctx, .Button, "Play reference", actions=alicorn.semantic_actions_add({}, .Press))
			_ = alicorn.tooltip(ctx, "Play the sound you searched with")
			if app.viewport_width >= 900 && similar.waveform.id != 0 {
				if ui.column(ctx, key="similar-waveform-slot", width=SIMILAR_WAVEFORM_WIDTH, height=36) {
					app.similar_waveform.node = ui.geometry_surface(ctx, "similar-waveform", height=36)
				}
			}
			if ui.column(ctx, key="similar-text", grow=1, gap=2, clip=true) {
				name := path_basename(similar.reference)
				if app.viewport_width >= 900 { name = fmt.tprintf("Sounds like %s", name) }
				_ = ui.text(ctx, name, key="similar-reference",
					style=ui.layout_style(width=-1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
				_ = alicorn.tooltip(ctx, similar.reference)
				message := similar_message(app)
				if len(message) == 0 { message = fmt.tprintf("Closest first, from %s", folder_label(similar.library)) }
				_ = ui.text(ctx, message, key="similar-message", size=12, color=muted,
					style=ui.layout_style(width=-1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
				_ = alicorn.tooltip(ctx, message)
			}
			if similar.status == "not_indexed" {
				if !app.state.indexing.active {
					if ui.button(ctx, "Index sounds", key="similar-index", width=128, height=32, variant=.Toolbar) {
						send(app, Command{op="index_sounds"})
					}
					_ = alicorn.tooltip(ctx, fmt.tprintf("Analyze the sounds in %s once. Your files are not changed; the index is kept in a .punks folder.", similar.library))
				}
			} else if similar.status != "failed" {
				similar_part_button(app, ctx, "Overall", "all", "Match the whole sound")
				similar_part_button(app, ctx, "Attack", "attack", "Match only how it starts")
				similar_part_button(app, ctx, "Tail", "tail", "Match only how it fades")
			}
			if ui.icon_button(ctx, "Close similar sounds", .Close, key="similar-close",
				style=ui.layout_style(width=32, height=32)) {
				send(app, Command{op="close_similar"})
			}
			_ = alicorn.tooltip(ctx, "Back to the previous list (Esc)")
		}
	}
}

similar_part_button :: proc(app: ^App, ctx: ^ui.UI, label, part, help: string) {
	selected := app.state.similar.part == part
	if ui.button(ctx, label, key=alicorn.key_string(part), width=78, height=32,
		state=ui.Button_State{selected=selected}, variant=.Quiet) && !selected {
		// The backend keeps the reference when no path is given.
		send(app, Command{op="find_similar", part=part})
	}
	// Checked, not Selected: Alicorn keeps a selected element in the accessibility
	// tree after its node is gone, and this strip closes.
	states: alicorn.Semantic_States
	if selected { states = alicorn.semantic_states_add(states, .Checked) }
	_ = alicorn.semantic_description(ctx, .Radio_Button, label, states=states,
		actions=alicorn.semantic_actions_add({}, .Press))
	_ = alicorn.tooltip(ctx, help)
}

// index_summary reports the last indexing run, including what it left out.
index_summary :: proc(app: ^App) -> string {
	report := app.state.indexing.report
	if len(report.library) == 0 { return "" }
	summary := fmt.tprintf("%d sounds indexed", report.sounds)
	if report.too_long > 0 { summary = fmt.tprintf("%s, %d longer than 4 seconds left out", summary, report.too_long) }
	if report.skipped > 0 { summary = fmt.tprintf("%s, %d silent or unusable", summary, report.skipped) }
	if report.failed > 0 { summary = fmt.tprintf("%s, %d could not be read", summary, report.failed) }
	return summary
}

similar_waveform_update :: proc(app: ^App, rt: ^alicorn.Runtime) {
	v := &app.similar_waveform
	if v.node == 0 { return }
	surface, ok := alicorn.gpu_surface_context(rt, v.node)
	if !ok || surface.logical_bounds.w <= 8 || surface.logical_bounds.h <= 0 { return }
	w, h := surface.logical_bounds.w, surface.logical_bounds.h
	if surface.payload_revision != 0 && v.drawn == app.state.similar.waveform &&
		v.width == w && v.height == h && v.drawn_accent == v.accent { return }
	segments: [SIMILAR_MAX_BARS+1]alicorn.GPU_Surface_Line_Segment
	segments[0] = {start={0, h/2}, end={w, h/2}, thickness=h, color=v.background}
	peaks := app.reference.peaks
	count := min(len(peaks), min(SIMILAR_MAX_BARS, int((w-8)/1.5)))
	for column in 0..<count {
		lo, hi := waveform_envelope(peaks, 0, len(peaks), column, count)
		x := 4+(f32(column)+0.5)*(w-8)/f32(count)
		top, bottom := h/2-hi*(h/2-3), h/2-lo*(h/2-3)
		segments[column+1] = {start={x, top}, end={x, max(top+1, bottom)}, thickness=1.25, color=v.accent}
	}
	if alicorn.gpu_surface_update_geometry(rt, v.node, segments[:count+1], nil) {
		v.drawn, v.width, v.height, v.drawn_accent = app.state.similar.waveform, w, h, v.accent
	}
}
