package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// How often the figures of a playing sound change. The playheads follow the sound
// by themselves.
TIME_TICK_NS :: u64(100_000_000)

// The frequent timer waits for a pause in typing before it searches, for the
// pointer to rest on a crowd of the map, and for the next figures of the time.
frequent_schedule :: proc(app: ^App, window: ui.Application_Context) {
	due := app.search_due_ns if app.pending_search else 0
	for other in ([?]u64{app.map_spread.due_ns, app.time_due_ns}) {
		if other != 0 && (due == 0 || other < due) { due = other }
	}
	if due == 0 {
		_ = ui.cancel_scheduled_wake(window, .Frequent)
		return
	}
	now := alicorn.runtime_monotonic_now_ns(ui.runtime_of(window))
	_ = ui.schedule_after(window, .Frequent, max(due, now+1_000_000)-now)
}

frequent_due :: proc(app: ^App, window: ui.Application_Context) {
	now := alicorn.runtime_monotonic_now_ns(ui.runtime_of(window))
	if app.pending_search && now >= app.search_due_ns {
		app.pending_search = false
		send(app, Command{op="search", query=app.search.text})
	}
	if app.map_spread.due_ns != 0 && now >= app.map_spread.due_ns { map_spread_due(app, window) }
	// The host describes once for the timer, which is all that the time needs.
	if app.time_due_ns != 0 && now >= app.time_due_ns { app.time_due_ns, app.time_now_ns = 0, now }
	time_schedule(app, window)
	if app.pending_search || app.map_spread.due_ns != 0 || app.time_due_ns != 0 { frequent_schedule(app, window) }
}

time_schedule :: proc(app: ^App, window: ui.Application_Context) {
	runs := app.state.playback.status == "playing" && app.state.playback.heard_at != 0
	if runs == (app.time_due_ns != 0) { return }
	app.time_due_ns = alicorn.runtime_monotonic_now_ns(ui.runtime_of(window))+TIME_TICK_NS if runs else 0
	frequent_schedule(app, window)
}

// The library and the similar sounds are the two ends of one workspace. This is
// how the current end divides the window. Alicorn shows the change between them:
// the panes say how they enter, leave and slide, and nothing here knows of it.
Workspace :: struct {
	sidebar, main, list, chart, compare: f32,
	// Whether the window has room for the map, and for the comparison beside it.
	map_fits, beside: bool,
	// The height between the toolbar and the deck.
	body: f32,
}

MAP_MIN_WINDOW :: SIDEBAR_MIN_WINDOW
COMPARE_MIN_WINDOW :: 1000
COMPARE_BELOW_HEIGHT :: 148

workspace_layout :: proc(app: ^App, ctx: ^ui.UI, sidebar_preferred: f32) -> Workspace {
	bounds := ui.viewport_bounds(ctx)
	width, scale := f32(app.viewport_width), text_scale(ctx.runtime)
	w := Workspace{map_fits=width >= MAP_MIN_WINDOW, beside=width >= COMPARE_MIN_WINDOW*min(scale, 1.2)}
	divider := f32(0)
	if width >= SIDEBAR_MIN_WINDOW {
		divider = 1
		if !app.state.similar.listed { w.sidebar = sidebar_preferred }
	}
	w.main = max(0, width-w.sidebar-divider)
	w.list = w.main
	if app.state.similar.listed && w.map_fits {
		grown := min(scale, 1.2)
		w.list = clamp(width*0.27, 264, 340)*grown
		if w.beside { w.compare = clamp(width*0.26, 288, 330)*grown }
		w.chart = max(0, w.main-w.list-w.compare)
	}
	w.body = max(120, bounds.h-title_height(ctx.runtime)-2-toolbar_height(app, ctx.runtime)-1-
		audition_layout(app, ctx).height-1-status_height(app, ctx.runtime))
	return w
}
