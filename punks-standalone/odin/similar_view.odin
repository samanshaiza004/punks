package main

import "core:fmt"
import "core:strings"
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

similar_strokes := [][]alicorn.Binding_Key{{{key=.S}}}
favorite_strokes := [][]alicorn.Binding_Key{{{key=.F}}}
back_strokes := [][]alicorn.Binding_Key{{{key=.Left, modifiers={.Alt}}}}
forward_strokes := [][]alicorn.Binding_Key{{{key=.Right, modifiers={.Alt}}}}

bindings_init :: proc(app: ^App) {
	app.bindings = {
		{command=COMMAND_FIND_SIMILAR, strokes=similar_strokes, scope="Global", description="Find similar sounds"},
		{command=COMMAND_FAVORITE, strokes=favorite_strokes, scope="Global", description="Add to or remove from favorites"},
		{command=COMMAND_BACK, strokes=back_strokes, scope="Global", description="Back"},
		{command=COMMAND_FORWARD, strokes=forward_strokes, scope="Global", description="Forward"},
	}
}

// A bare letter only runs a command by taking precedence over text, so it must
// not while the search field has the keyboard. Reading the focus while
// describing makes a change of focus describe again, which keeps this current.
bindings_update :: proc(app: ^App, rt: ^alicorn.Runtime) {
	preempt := app.search_node == 0 || alicorn.focused_node(rt) != app.search_node
	app.bindings[0].preempt_text, app.bindings[1].preempt_text = preempt, preempt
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

// go_through_history moves through the references of a search by sound, or
// through folders where there is no such search.
go_through_history :: proc(app: ^App, forward: bool) {
	if app.state.similar.listed {
		send(app, Command{op="similar_forward" if forward else "similar_back"})
	} else {
		send(app, Command{op="forward" if forward else "back"})
	}
}

on_command :: proc(app: ^App, _window: ui.Application_Context, command: alicorn.Action_ID) {
	switch command {
	case COMMAND_FIND_SIMILAR:
		if !can_find_similar(app) { return }
		// The selected row is what the person is looking at; the deck may still
		// be loading it.
		path := app.state.selected.path
		if len(path) == 0 || app.state.selected.directory { path = audition_path(app) }
		find_similar(app, path)
	case COMMAND_FAVORITE:
		selected := app.state.selected
		if len(selected.path) > 0 && !selected.directory {
			send(app, Command{op="favorite", path=selected.path, after=!selected.favorite})
		}
	case COMMAND_BACK: go_through_history(app, false)
	case COMMAND_FORWARD: go_through_history(app, true)
	}
}

// open_row_menu opens the menu of a sound's row.
open_row_menu :: proc(app: ^App, window: ui.Application_Context, node: alicorn.Node_ID, position: [2]f32) -> bool {
	entry, found := row_entry(app, ui.runtime_of(window), node)
	if !found || entry.directory || len(entry.path) == 0 { return false }
	delete(app.menu_path)
	app.menu_path = strings.clone(entry.path)
	app.menu_favorite = entry.favorite
	return ui.open_context_menu(window, position, node)
}

render_overlays :: proc(app: ^App, ctx: ^ui.UI) {
	if menu, open := ui.context_menu_begin(ctx, "sound-row-menu"); open {
		ui.context_menu_item(ctx, COMMAND_FIND_SIMILAR, "Find similar")
		ui.context_menu_item(ctx, COMMAND_PLAY_ROW, "Play")
		ui.context_menu_item(ctx, COMMAND_FAVORITE, "Remove from favorites" if app.menu_favorite else "Add to favorites")
		switch ui.context_menu_end(ctx, menu) {
		case COMMAND_FIND_SIMILAR:
			find_similar(app, app.menu_path)
		case COMMAND_PLAY_ROW:
			send(app, Command{op="play_file", path=app.menu_path})
		case COMMAND_FAVORITE:
			send(app, Command{op="favorite", path=app.menu_path, after=!app.menu_favorite})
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

// render_similar_toolbar takes the place of the location while similar sounds
// are listed: the way back, the way here, and what is being matched.
render_similar_toolbar :: proc(app: ^App, ctx: ^ui.UI) {
	scale := text_scale(ctx.runtime)
	height := max(32, 30*scale)
	if !toolbar_stacked(app, scale) {
		if ui.row(ctx, key="similar-toolbar", height=height+16, gap=8, align=.Center, clip=true, label="similar-toolbar") {
			toolbar_inset(ctx, "similar-toolbar-start")
			similar_way(app, ctx, height)
			if f32(app.viewport_width) >= 760*scale { _ = panel_label(ctx, "MATCH", "similar-match-label") }
			similar_choices(app, ctx, scale)
			toolbar_inset(ctx, "similar-toolbar-end")
		}
		return
	}
	if ui.column(ctx, key="similar-toolbar", height=2*height+14, gap=2, justify=.Center, clip=true, label="similar-toolbar") {
		if ui.row(ctx, key="similar-toolbar-way", height=height, gap=8, align=.Center, clip=true) {
			toolbar_inset(ctx, "similar-toolbar-start")
			similar_way(app, ctx, height)
		}
		if ui.row(ctx, key="similar-toolbar-match", height=height+4, gap=8, align=.Center, clip=true) {
			toolbar_inset(ctx, "similar-match-start")
			similar_choices(app, ctx, scale)
		}
	}
}

similar_way :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	scale := text_scale(ctx.runtime)
	place := "library"
	if count := len(app.state.breadcrumbs); count > 0 { place = app.state.breadcrumbs[count-1] }
	if app.state.favorites_listed { place = "Favorites" }
	label := fmt.tprintf("Back to %s", place)
	if key_button(app, ctx, label, "similar-close", clamp(crumb_width(label, 1)+34, 100, 220)*scale, height,
		{glyph=.Back, label=label, tip="Back to where you were (Esc)"}) {
		send(app, Command{op="close_similar"})
	}
	if key_button(app, ctx, "Previous reference", "similar-back", 30, height,
		{glyph=.Back, quiet=true, disabled=!app.state.similar.can_go_back, tip="Previous reference (Alt+Left)"}) {
		send(app, Command{op="similar_back"})
	}
	if key_button(app, ctx, "Next reference", "similar-forward", 30, height,
		{glyph=.Forward, quiet=true, disabled=!app.state.similar.can_go_forward, tip="Next reference (Alt+Right)"}) {
		send(app, Command{op="similar_forward"})
	}
	message := similar_message(app)
	if len(message) == 0 {
		message = fmt.tprintf("%d match%s in %s", app.state.total, "" if app.state.total == 1 else "es", folder_label(app.state.similar.library))
	}
	_ = ui.text(ctx, message, key="similar-message", size=SIZE_CONTROL, color=ui.rgb(INK_2),
		style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
}

// The strip speaks for a search that has no results to show yet, or for the
// reference where the window is too narrow for the comparison.
render_similar_strip :: proc(app: ^App, ctx: ^ui.UI) {
	similar := app.state.similar
	listed := similar.listed && !app.workspace.map_fits
	asking := similar.status == "not_indexed" || similar.status == "failed"
	if !listed && !(asking && !similar.listed) { return }
	scale := text_scale(ctx.runtime)
	compact := main_width(app) < 560*scale
	line := max(36, 38*scale)
	second := compact && similar.status == "not_indexed" && !app.state.indexing.active
	height := line+2*SIMILAR_PADDING
	if second { height += line+DECK_GAP }
	if ui.panel(ctx, key="similar-strip", height=height, padding=SIMILAR_PADDING, gap=DECK_GAP, clip=true,
		fill=ui.rgb(BODY), label="Similar sounds") {
		if ui.row(ctx, key="similar-strip-row", height=line, gap=10, align=.Center, clip=true) {
			badge(ctx, "A", "similar-reference-badge", REF, scale*1.3)
			if key_button(app, ctx, "Play reference", "similar-play", 36, 32, {glyph=.Play, tip="Play the sound you searched with"}) {
				send(app, Command{op="play_file", path=similar.reference})
			}
			if main_width(app) >= 440 { similar_waveform(app, ctx, line) }
			similar_text(app, ctx, line)
			if !listed {
				if !compact { similar_choices(app, ctx, scale) }
				if ui.icon_button(ctx, "Close similar sounds", .Close, key="similar-strip-close",
					style=ui.layout_style(width=32, height=32)) {
					send(app, Command{op="close_similar"})
				}
				_ = alicorn.tooltip(ctx, "Back to the previous list (Esc)")
			}
		}
		if second {
			if ui.row(ctx, key="similar-strip-second", height=line, gap=10, align=.Center, clip=true) {
				similar_choices(app, ctx, scale)
			}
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
		_ = ui.text(ctx, name, key="similar-reference", size=SIZE_ROW,
			style=ui.layout_style(width=-1), text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700})
		_ = alicorn.tooltip(ctx, similar.reference)
		message := similar_message(app)
		if len(message) == 0 { message = fmt.tprintf("Closest first, from %s", folder_label(similar.library)) }
		color := ui.rgb(DANGER if similar.status == "failed" else INK_2)
		_ = ui.text(ctx, message, key="similar-strip-message", size=SIZE_META, color=color,
			style=ui.layout_style(width=-1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
		_ = alicorn.tooltip(ctx, message)
		indexing := app.state.indexing
		if similar.status == "not_indexed" && indexing.active && indexing.total > 0 {
			done := clamp(f32(indexing.done)/f32(indexing.total), 0.01, 0.99)
			if ui.row(ctx, key="similar-progress", height=3) {
				if ui.panel(ctx, key="similar-progress-done", height=3, grow=done, fill=ui.rgb(REF)) {}
				if ui.panel(ctx, key="similar-progress-left", height=3, grow=1-done, fill=ui.rgb(RULE)) {}
			}
		}
		alicorn.container_end(ctx)
	}
}

// What the search can be asked for next: indexing first, then which part of
// the sound to match.
similar_choices :: proc(app: ^App, ctx: ^ui.UI, scale: f32) {
	similar := app.state.similar
	if similar.status == "not_indexed" {
		if !app.state.indexing.active {
			if key_button(app, ctx, "Index sounds", "similar-index", 112*scale, 32, {label="Index sounds",
				tip=fmt.tprintf("Analyze the sounds in %s once. Your files are not changed; the index is kept in a .punks folder.", similar.library)}) {
				send(app, Command{op="index_sounds"})
			}
		}
	} else if similar.status != "failed" {
		if ui.panel(ctx, key="similar-parts-group", width=group_width(3, 66*scale), height=GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING,
			padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=CLEAR) {
			if ui.row(ctx, key="similar-parts", height=GROUP_KEY_HEIGHT*scale) {
				similar_part_button(app, ctx, scale, "Overall", "all", "Match the whole sound")
				similar_part_button(app, ctx, scale, "Attack", "attack", "Match only how it starts")
				similar_part_button(app, ctx, scale, "Tail", "tail", "Match only how it fades")
			}
		}
	}
}

similar_part_button :: proc(app: ^App, ctx: ^ui.UI, scale: f32, label, part, help: string) {
	selected := app.state.similar.part == part
	if key_button(app, ctx, label, part, 66*scale, GROUP_KEY_HEIGHT*scale, {label=label, held=selected, radio=true, quiet=true, tip=help}) && !selected {
		// The backend keeps the reference when no path is given.
		send(app, Command{op="find_similar", part=part})
	}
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
