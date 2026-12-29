package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

path_basename :: proc(value: string) -> string {
	start := 0
	for index := 0; index < len(value); index += 1 {
		if value[index] == '/' || value[index] == '\\' {
			start = index+1
		}
	}
	return value[start:]
}

render_workspace :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	// A scoped UI helper must enclose its children in its positive if block.
	// Filling panes use height=-1; the helper default is content-sized.
	if ui.panel(ctx, key="punks-workspace", height=-1, grow=1, clip=true,
		fill=alicorn.style_color(ctx, .Window_Background)) {
		render_title_row(app, rt, ctx)
		rule(ctx, "title-rule", RULE, 2)
		render_toolbar(app, ctx)
		rule(ctx, "toolbar-rule")
		app.folder_node = 0
		if app.viewport_width < SIDEBAR_MIN_WINDOW {
			// The results list folders too, so nothing is lost with the sidebar.
			app.workspace = workspace_layout(app, ctx, 0)
			render_main(app, ctx)
		} else {
			listed := app.state.similar.listed
			split := alicorn.split_begin(
				ctx, alicorn.key_string("punks-library-split"), .Horizontal, SIDEBAR_WIDTH,
				min_first=0 if listed else 170, min_second=360,
				style=ui.layout_style(.Row, grow=1, clip=true),
				label="Punks library workspace",
			)
			app.workspace = workspace_layout(app, ctx, max(split.position, 170))
			// The sidebar and what is beside it move as one.
			_ = ui.motion_continuity(ctx, split.id, .Slide)
			pane := alicorn.DEFAULT_SPLIT_PANE_STYLE
			// The split keeps the width it was dragged to.
			if listed { pane.max_width = 0 }
			alicorn.split_first_begin(ctx, split, pane)
			if !listed {
				if ui.panel(ctx, key="library-sidebar", height=-1, grow=1, fill=CLEAR, label="library-sidebar") {
					_ = ui.motion_presence(ctx, ui.current_container(ctx), {-app.workspace.sidebar-1, 0})
					render_sidebar(app, ctx)
				}
			}
			alicorn.split_first_end(ctx, split)
			alicorn.split_divider(ctx, split, thickness=1, hit_size=10, color=ui.rgb(BODY if listed else RULE))
			alicorn.split_second_begin(ctx, split)
			render_main(app, ctx)
			alicorn.split_second_end(ctx, split)
			alicorn.split_end(ctx, split)
		}
		// One deck under both workspaces, at the same place in the window.
		rule(ctx, "deck-rule")
		render_audio_deck(app, ctx)
		rule(ctx, "status-rule")
		render_status_line(app, ctx)
	}
}

// render_main is the results, with what a search by sound opens beside them.
render_main :: proc(app: ^App, ctx: ^ui.UI) {
	w := app.workspace
	exploring := app.state.similar.listed && w.map_fits
	if ui.column(ctx, height=-1, grow=1, clip=true, label="audio-browser-main") {
		render_filters(app, ctx)
		render_similar_strip(app, ctx)
		if ui.row(ctx, key="workspace-panes", height=-1, grow=1, clip=true, label="workspace-panes") {
			if ui.column(ctx, key="results-pane", width=w.list if exploring else -1, height=-1, grow=0 if exploring else 1, clip=true) {
				render_results(app, ctx)
			}
			if exploring { render_exploration(app, ctx, w) }
		}
	}
}

title_height :: proc(rt: ^alicorn.Runtime) -> f32 { return max(TITLE_HEIGHT, 34*text_scale(rt)) }

status_height :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 { return max(STATUS_HEIGHT, 26*text_scale(rt)) }

// The status line says what the library is like and what is being done, and
// offers the one thing there is to do about it. The toolbar has the count.
render_status_line :: proc(app: ^App, ctx: ^ui.UI) {
	library := library_status(app)
	message, offer := library.text, library.offer
	busy := ""
	if !app.state.ready { busy = "Starting backend…" }
	if app.state.searching { busy = "Searching audio…" }
	if app.state.filter.total > 0 {
		busy = fmt.tprintf("Reading lengths: %d / %d", app.state.filter.done, app.state.filter.total)
	}
	if app.state.similar.status == "searching" { busy = "Searching by sound…" }
	if app.state.scanning && app.state.scan_total > 0 {
		busy = fmt.tprintf("Reading the folder: %s of %s", grouped(app.state.scan_done), grouped(app.state.scan_total))
	}
	view := app_audition_view(app)
	if len(view.message) > 0 { busy = view.message }
	if len(busy) > 0 { message, offer = busy, "" }
	// The strip offers it already, in the middle of the window.
	if app.state.similar.status == "not_indexed" { offer = "" }
	scale := text_scale(ctx.runtime)
	height := status_height(app, ctx.runtime)
	if ui.row(ctx, key="status-row", height=height, gap=10, align=.Center, clip=true) {
		_ = ui.text(ctx, "", key="status-inset", style=ui.layout_style(width=0))
		_ = ui.text(ctx, message, size=SIZE_META, key="application-status",
			text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=ui.rgb(INK_2))
		if len(offer) > 0 {
			updates := app.state.indexing.indexed
			width := 62*scale if updates else min(text_width(ctx.runtime, offer, SIZE_CONTROL*scale, 600)+16, f32(app.viewport_width)-24)
			if key_button(app, ctx, "Update index" if updates else offer, "update-index", width, height-2, {label=offer, quiet=!updates, tip=INDEX_TIP}) {
				send(app, Command{op="index_sounds"})
			}
		}
		_ = ui.text(ctx, "", key="status-space", style=ui.layout_style(width=0, grow=1))
		// Not an error: browsing and search work without a device.
		if len(view.notice) > 0 {
			_ = ui.box(ctx, key="audio-notice-lamp", size=8, radius=4, fill=CLEAR, stroke=ui.border(2, ui.rgb(DANGER)))
			_ = ui.text(ctx, "Audio output unavailable", size=SIZE_META, key="audio-notice", color=ui.rgb(INK_2))
			_ = alicorn.tooltip(ctx, view.notice)
		}
		_ = ui.text(ctx, "", key="status-end", style=ui.layout_style(width=0))
	}
}
