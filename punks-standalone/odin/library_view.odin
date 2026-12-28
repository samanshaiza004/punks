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
	if ui.panel(ctx, key="punks-workspace", height=-1, grow=1,
		padding=punks_style_length(ctx, app.style_roles.workspace_inset, 10),
		gap=punks_style_length(ctx, app.style_roles.pane_gap, 8),
		clip=true, fill=alicorn.style_color(ctx, .Window_Background)) {
		render_title_row(app, rt, ctx)
		split := alicorn.split_begin(
			ctx, alicorn.key_string("punks-library-split"), .Horizontal, 216,
			min_first=170, min_second=360,
			style=ui.layout_style(.Row, grow=1, gap=8, clip=true),
			label="Punks library workspace",
		)
		alicorn.split_first_begin(ctx, split)
		render_sidebar(app, ctx)
		alicorn.split_first_end(ctx, split)
		alicorn.split_divider(ctx, split, thickness=2, hit_size=10)
		alicorn.split_second_begin(ctx, split)
		if ui.column(ctx, height=-1, grow=1, gap=8, clip=true, label="audio-browser-main") {
			render_location_toolbar(app, ctx)
			render_similar(app, ctx)
			render_results(app, ctx)
			render_audio_deck(app, ctx)
		}
		alicorn.split_second_end(ctx, split)
		alicorn.split_end(ctx, split)
		message := fmt.tprintf("%d items", app.state.total)
		if summary := index_summary(app); similar_open(app) && len(summary) > 0 { message = summary }
		if app.state.indexing.active {
			message = fmt.tprintf("Indexing sounds in %s: %d / %d", folder_label(app.state.indexing.library),
				app.state.indexing.done, app.state.indexing.total)
		}
		if !app.state.ready { message = "Starting backend…" }
		if app.state.searching { message = "Searching audio…" }
		if app.state.scanning && app.state.scan_total > 0 {
			message = fmt.tprintf("Indexing %d / %d", app.state.scan_done, app.state.scan_total)
		}
		view := app_audition_view(app)
		if len(view.message) > 0 { message = view.message }
		stale := 0 if app.state.indexing.active else app.state.indexing.stale_files
		line := f32(28 if stale > 0 else 18)
		if ui.row(ctx, key="status-line", height=line, gap=12, align=.Center, clip=true) {
			_ = ui.text(ctx, message, size=12, key="application-status", style=ui.layout_style(grow=1, height=18),
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=alicorn.style_color(ctx, .Muted_Text))
			if stale > 0 {
				if ui.button(ctx, fmt.tprintf("Update index (%d)", stale), key=alicorn.key_string("update-index"),
					height=line, variant=.Quiet) {
					send(app, Command{op="index_sounds"})
				}
			}
			// Not an error: browsing and search work without a device.
			if len(view.notice) > 0 {
				_ = ui.text(ctx, "Audio output unavailable", size=12, key="audio-notice", style=ui.layout_style(height=18),
					color=alicorn.style_color(ctx, .Muted_Text))
				_ = alicorn.tooltip(ctx, view.notice)
			}
		}
	}
}
