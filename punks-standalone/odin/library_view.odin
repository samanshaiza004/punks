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

counted :: proc(count: int, thing: string) -> string {
	return fmt.tprintf("%d %s%s", count, thing, "" if count == 1 else "s")
}

render_workspace :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	// A scoped UI helper must enclose its children in its positive if block.
	// Filling panes use height=-1; the helper default is content-sized.
	if ui.panel(ctx, key="punks-workspace", height=-1, grow=1, clip=true,
		fill=alicorn.style_color(ctx, .Window_Background)) {
		render_title_row(app, rt, ctx)
		rule(ctx, "title-rule", RULE, 2)
		app.folder_node = 0
		if app.viewport_width < SIDEBAR_MIN_WINDOW {
			// The results list folders too, so nothing is lost with the sidebar.
			app.workspace = workspace_layout(app, ctx, 0)
			render_main(app, ctx)
		} else {
			split := alicorn.split_begin(
				ctx, alicorn.key_string("punks-library-split"), .Horizontal, SIDEBAR_WIDTH,
				min_first=0 if app.shift.at > 0 else 170, min_second=360,
				style=ui.layout_style(.Row, grow=1, clip=true),
				label="Punks library workspace",
			)
			w := workspace_layout(app, ctx, max(split.position, 170))
			app.workspace = w
			// The split keeps the width it was dragged to; only the pane's limit
			// follows the shift.
			folding := w.eased > 0
			pane := alicorn.DEFAULT_SPLIT_PANE_STYLE
			if folding { pane.max_width = w.sidebar }
			alicorn.split_first_begin(ctx, split, pane)
			if w.eased < 1 {
				if ui.panel(ctx, key="library-sidebar", width=w.sidebar_full if folding else -1, height=-1, grow=1, fill=CLEAR, label="library-sidebar") {
					render_sidebar(app, ctx)
				}
			}
			alicorn.split_first_end(ctx, split)
			alicorn.split_divider(ctx, split, thickness=1, hit_size=10, color=ui.rgb(BODY if w.eased == 1 else RULE))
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
	if ui.column(ctx, height=-1, grow=1, clip=true, label="audio-browser-main") {
		if app.state.similar.listed {
			render_similar_toolbar(app, ctx)
		} else {
			render_location_toolbar(app, ctx)
		}
		rule(ctx, "toolbar-rule")
		render_filters(app, ctx)
		render_similar_strip(app, ctx)
		if ui.row(ctx, key="workspace-panes", height=-1, grow=1, clip=true, label="workspace-panes") {
			if ui.column(ctx, key="results-pane", width=w.list if w.eased > 0 else -1, height=-1, grow=0 if w.eased > 0 else 1, clip=true) {
				render_results(app, ctx)
			}
			if w.map_fits && w.eased > 0 { render_exploration(app, ctx, w) }
		}
	}
}

title_height :: proc(rt: ^alicorn.Runtime) -> f32 { return max(TITLE_HEIGHT, 34*text_scale(rt)) }

status_height :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 {
	scale := text_scale(rt)
	height := max(STATUS_HEIGHT, 20*scale)
	if !app.state.indexing.active && app.state.indexing.stale_files > 0 { height = max(height, 28*scale) }
	return height
}

render_status_line :: proc(app: ^App, ctx: ^ui.UI) {
	message := counted(app.state.total, "item")
	if summary := index_summary(app); similar_open(app) && len(summary) > 0 { message = summary }
	if app.state.indexing.active {
		message = fmt.tprintf("Indexing sounds in %s: %d / %d", folder_label(app.state.indexing.library),
			app.state.indexing.done, app.state.indexing.total)
	}
	if !app.state.ready { message = "Starting backend…" }
	if app.state.searching { message = "Searching audio…" }
	if app.state.filter.total > 0 {
		message = fmt.tprintf("Reading lengths: %d / %d", app.state.filter.done, app.state.filter.total)
	}
	if app.state.similar.status == "searching" { message = "Searching by sound…" }
	if app.state.scanning && app.state.scan_total > 0 {
		message = fmt.tprintf("Indexing %d / %d", app.state.scan_done, app.state.scan_total)
	}
	view := app_audition_view(app)
	if len(view.message) > 0 { message = view.message }
	stale := 0 if app.state.indexing.active else app.state.indexing.stale_files
	scale := text_scale(ctx.runtime)
	height := status_height(app, ctx.runtime)
	if ui.row(ctx, key="status-row", height=height, gap=12, align=.Center, clip=true) {
		_ = ui.text(ctx, "", key="status-inset", style=ui.layout_style(width=0))
		_ = ui.text(ctx, message, size=SIZE_META, key="application-status", style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=ui.rgb(INK_2))
		if stale > 0 {
			label := fmt.tprintf("Update index (%d)", stale)
			if key_button(app, ctx, label, "update-index", 148*scale, height-2, {label=label}) {
				send(app, Command{op="index_sounds"})
			}
		}
		// Not an error: browsing and search work without a device.
		if len(view.notice) > 0 {
			_ = ui.box(ctx, key="audio-notice-lamp", size=8, radius=4, fill=CLEAR, stroke=ui.border(2, ui.rgb(DANGER)))
			_ = ui.text(ctx, "Audio output unavailable", size=SIZE_META, key="audio-notice", color=ui.rgb(INK_2))
			_ = alicorn.tooltip(ctx, view.notice)
		}
		_ = ui.text(ctx, "", key="status-end", style=ui.layout_style(width=0))
	}
}
