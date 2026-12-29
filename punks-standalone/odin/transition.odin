package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The library and the similar sounds are the two ends of one workspace. shift
// says how far between them it is; every width in it follows from that, so the
// change can turn back at any moment from wherever it has got to.

SHIFT_NS :: 200_000_000
SHIFT_FRAME_NS :: 8_000_000

Shift :: struct {
	at, target: f32,
	stepped_ns: u64,
}

shifting :: proc(app: ^App) -> bool { return app.shift.at != app.shift.target }

// shift_eased starts and ends gently in both directions.
shift_eased :: proc(app: ^App) -> f32 {
	t := app.shift.at
	return t*t*(3-2*t)
}

// shift_follow heads for the end that the state asks for. snap goes there at
// once, as changing tabs does.
shift_follow :: proc(app: ^App, window: ui.Application_Context, snap: bool) {
	target := f32(1) if app.state.similar.listed else 0
	rt := ui.runtime_of(window)
	if snap || alicorn.style_root_accessibility_observation_get(rt).preferences.reduce_motion {
		app.shift.at, app.shift.target = target, target
		return
	}
	if app.shift.target == target { return }
	app.shift.target = target
	app.shift.stepped_ns = alicorn.runtime_monotonic_now_ns(rt)
	frequent_schedule(app, window)
}

shift_step :: proc(app: ^App, now: u64) {
	if !shifting(app) { return }
	// At least a millisecond, so that a clock standing still cannot hold it up.
	passed := max(now-min(now, app.shift.stepped_ns), 1_000_000)
	app.shift.stepped_ns = now
	delta := f32(f64(passed)/SHIFT_NS)
	if app.shift.at < app.shift.target {
		app.shift.at = min(app.shift.at+delta, app.shift.target)
	} else {
		app.shift.at = max(app.shift.at-delta, app.shift.target)
	}
}

// Typing in the search field and the shift share the one frequent timer: it is
// set for whichever comes first.
frequent_schedule :: proc(app: ^App, window: ui.Application_Context) {
	due := max(u64)
	if app.pending_search { due = app.search_due_ns }
	if shifting(app) { due = min(due, app.shift.stepped_ns+SHIFT_FRAME_NS) }
	if due == max(u64) {
		_ = ui.cancel_scheduled_wake(window, .Frequent)
		return
	}
	now := alicorn.runtime_monotonic_now_ns(ui.runtime_of(window))
	_ = ui.schedule_after(window, .Frequent, max(due, now+1_000_000)-now)
}

frequent_due :: proc(app: ^App, window: ui.Application_Context) {
	now := alicorn.runtime_monotonic_now_ns(ui.runtime_of(window))
	shift_step(app, now)
	if app.pending_search && now >= app.search_due_ns {
		app.pending_search = false
		send(app, Command{op="search", query=app.search.text})
	}
	if app.pending_search || shifting(app) { frequent_schedule(app, window) }
}

// Workspace is how this description divides the window. Contents that are being
// covered or revealed keep their final width and are clipped, so nothing in them
// moves or wraps while a pane does.
Workspace :: struct {
	eased: f32,
	sidebar, sidebar_full, main: f32,
	list, chart, chart_full, compare, compare_full: f32,
	// Whether the window has room for the map, and for the comparison beside it.
	map_fits, beside: bool,
	// The height between the toolbar and the deck.
	body: f32,
}

MAP_MIN_WINDOW :: SIDEBAR_MIN_WINDOW
COMPARE_MIN_WINDOW :: 1000
COMPARE_BELOW_HEIGHT :: 148

mix :: proc(a, b, t: f32) -> f32 { return a+(b-a)*t }

workspace_layout :: proc(app: ^App, ctx: ^ui.UI, sidebar_preferred: f32) -> Workspace {
	bounds := ui.viewport_bounds(ctx)
	width, scale := f32(app.viewport_width), text_scale(ctx.runtime)
	w := Workspace{eased=shift_eased(app), map_fits=width >= MAP_MIN_WINDOW, beside=width >= COMPARE_MIN_WINDOW*min(scale, 1.2)}
	divider := f32(0)
	if width >= SIDEBAR_MIN_WINDOW {
		divider = 1
		w.sidebar_full = sidebar_preferred
		w.sidebar = mix(sidebar_preferred, 0, w.eased)
	}
	w.main = max(0, width-w.sidebar-divider)
	w.list = w.main
	if w.map_fits {
		grown := min(scale, 1.2)
		list := clamp(width*0.27, 264, 340)*grown
		if w.beside { w.compare_full = clamp(width*0.24, 250, 320)*grown }
		w.chart_full = max(0, width-divider-list-w.compare_full)
		w.list = mix(w.main, list, w.eased)
		w.compare = w.compare_full*w.eased
		w.chart = max(0, w.main-w.list-w.compare)
	}
	w.body = max(120, bounds.h-title_height(ctx.runtime)-2-toolbar_height(app, ctx.runtime)-1-
		audition_layout(app, ctx).height-1-status_height(app, ctx.runtime))
	return w
}
