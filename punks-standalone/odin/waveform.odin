package main

import "core:fmt"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The ordinary slider owns focus, keyboard/AX range actions and drag capture. Two
// inert canvases cover its stock presentation: the peaks, and what moves.
Waveform_View :: struct {
	pending, dragging, sent: bool,
	fraction: f32,
	zoom, center_fraction: f32,
	pending_time, sent_time: f64,
	request_id: u64,
	last_send: time.Time,
}

waveform_seek_node :: proc(rt: ^alicorn.Runtime) -> alicorn.Node_ID {
	node, _ := alicorn.node_by_key(rt, alicorn.key_string("audition-seek"), .Slider)
	return node
}

waveform_zoom_level :: proc(v: ^Waveform_View) -> f32 {
	if v.zoom <= 0 { return 1 }
	return clamp(v.zoom, 1, 128)
}

waveform_view_fraction :: proc(app: ^App) -> (start, span: f32) {
	zoom := waveform_zoom_level(&app.waveform_view)
	span = 1/zoom
	center := app.waveform_view.center_fraction
	if center <= 0 { center = 0.5 }
	start = clamp(center-span/2, 0, 1-span)
	return start, span
}

waveform_visible_interval :: proc(app: ^App) -> (start, duration: f64) {
	normalized_start, normalized_span := waveform_view_fraction(app)
	if app.waveform.duration <= 0 { return app.waveform.start, 0 }
	return app.waveform.start+f64(normalized_start)*app.waveform.duration,
		f64(normalized_span)*app.waveform.duration
}

waveform_position :: proc(app: ^App) -> f64 {
	if app.waveform_view.pending { return app.waveform_view.pending_time }
	return app.state.playback.position
}

waveform_fraction :: proc(app: ^App) -> f32 {
	view_start, view_duration := waveform_visible_interval(app)
	if view_duration <= 0 { return 0 }
	return clamp(f32((waveform_position(app)-view_start)/view_duration), 0, 1)
}

// zoom_step answers the zoom keys: +1 goes in, -1 out, and 0 shows everything. It
// is the map's where there is one, and else the waveform's.
zoom_step :: proc(app: ^App, way: int) {
	if app.state.similar.listed && app.workspace.map_fits {
		if way == 0 { app.map_view = {}; return }
		map_zoom_to(&app.map_view, map_zoom(app.map_view)*(1.4 if way > 0 else 1/1.4))
	} else if waveform_ready(app) {
		waveform_zoom_to(app, 1 if way == 0 else waveform_zoom_level(&app.waveform_view)*(1.25 if way > 0 else 1/1.25))
	}
}

waveform_zoom_to :: proc(app: ^App, requested_zoom: f32, anchor_fraction := f32(0.5)) {
	v := &app.waveform_view
	old_start, old_span := waveform_view_fraction(app)
	anchor_position := clamp(anchor_fraction, 0, 1)
	anchor := old_start+anchor_position*old_span
	zoom := clamp(requested_zoom, 1, 128)
	new_span := 1/zoom
	new_start := clamp(anchor-anchor_position*new_span, 0, 1-new_span)
	v.zoom = zoom
	v.center_fraction = new_start+new_span/2
}

waveform_pan_by :: proc(app: ^App, view_widths: f32) {
	v := &app.waveform_view
	start, span := waveform_view_fraction(app)
	new_start := clamp(start+view_widths*span, 0, 1-span)
	v.center_fraction = new_start+span/2
}

row_playable :: proc(app: ^App) -> bool {
	return len(app.state.selected.id) > 0 && !app.state.selected.directory
}

// Play acts on the selected row. With none, as after a sound search starts, it
// replays the file whose waveform is in the deck.
playback_command :: proc(app: ^App) -> Command {
	switch app.state.playback.status {
	case "playing": return {op="pause"}
	case "paused": return {op="resume"}
	}
	// The closest match is chosen before it is heard, with A still in the deck.
	unheard := app.state.similar.listed && deck_signal(app) == .Reference && settings_now(app).preview_on_click
	if (!row_playable(app) || unheard) && len(app.state.waveform_file) > 0 {
		return {op="play_file", path=app.state.waveform_file}
	}
	return {op="play"}
}

toggle_playback :: proc(app: ^App) { send(app, playback_command(app)) }

waveform_seek :: proc(app: ^App, requested: f32, final := false) {
	if !waveform_ready(app) { return }
	v := &app.waveform_view
	fraction := clamp(requested, 0, 1)
	view_start, view_duration := waveform_visible_interval(app)
	if view_duration <= 0 { return }
	target := view_start+f64(fraction)*view_duration
	duplicate := v.pending && v.sent && v.sent_time == target
	v.fraction = fraction
	v.pending_time = target
	v.pending = true
	// Latest-wins dragging: send at most 25 seeks/s, then always send release.
	if !final && v.sent && v.dragging && time.since(v.last_send) < 40*time.Millisecond { return }
	if !final && duplicate { return }
	app.next_diagnostic_request_id += 1
	v.request_id = app.next_diagnostic_request_id
	send(app, Command{op="seek", waveform=app.state.waveform, path=app.waveform.file,
		seconds=target, request_id=v.request_id})
	v.sent = true
	v.sent_time = target
	v.last_send = time.now()
}

format_audio_time :: proc(seconds: f64) -> string {
	centiseconds := u64(max(0, seconds)*100+0.5)
	return fmt.tprintf("%d:%02d.%02d", centiseconds/6000, (centiseconds/100)%60, centiseconds%100)
}

// A zoom key beside the waveform.
waveform_zoom_key :: proc(app: ^App, ctx: ^ui.UI, name, key, label, help: string, disabled: bool, zoom: f32, height: f32) {
	if key_button(app, ctx, name, key, ZOOM_KEY_WIDTH, height, {label=label, disabled=disabled, quiet=true, tip=help}) {
		waveform_zoom_to(app, zoom)
	}
}

ZOOM_KEY_WIDTH :: 30
WAVEFORM_ZOOM_WIDTH :: 3*ZOOM_KEY_WIDTH+2*GROUP_PADDING

render_waveform :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	v := &app.waveform_view
	ready := waveform_ready(app)
	zoom := waveform_zoom_level(v)
	graph_height := layout.waveform
	if ui.row(ctx, key="waveform-layout", height=graph_height, gap=8, align=.Center, clip=true) {
		columns := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
		rows := [1]alicorn.Grid_Track{alicorn.grid_fixed(graph_height)}
		if alicorn.grid_begin(ctx, alicorn.key_string("waveform-timeline"), columns[:], rows[:],
			style=ui.layout_style(height=graph_height, grow=1, clip=true)) != 0 {
			owner := alicorn.container_begin(ctx, .Container, key="waveform-seek-owner", style=ui.layout_style(height=graph_height))
			fraction := waveform_fraction(app) if ready else 0
			result := alicorn.slider_f32(ctx, "Waveform position", fraction, 0, 1,
				key=alicorn.key_string("audition-seek"), style=ui.layout_style(height=graph_height), disabled=!ready)
			view_start, view_duration := waveform_visible_interval(app)
			_ = alicorn.semantic_range_value_text(ctx, fmt.tprintf("%.2f of %.2f seconds",
				view_start+f64(fraction)*view_duration, app.state.playback.duration))
			_ = alicorn.tooltip(ctx, "Click or drag to seek; Ctrl+wheel up zooms in at the pointer; wheel pans; Fit shows the whole recording; arrows, Home and End seek; Space plays or pauses")
			if result.activated { waveform_seek(app, result.value) }
			alicorn.container_end(ctx)
			_ = alicorn.grid_cell(ctx, owner, 0, 0)
			peaks := waveform_peaks(app, ctx, graph_height, ready)
			_ = alicorn.grid_cell(ctx, peaks, 0, 0)
			head := waveform_playhead(app, ctx, graph_height, ready)
			_ = alicorn.grid_cell(ctx, head, 0, 0)
			placeholder := ""
			view := app_audition_view(app)
			#partial switch view.deck {
			case .Load_Failed: placeholder = fmt.tprintf("Could not load this file: %s", view.failure)
			case .Loading: if !ready { placeholder = "Loading waveform…" }
			case .Nothing_Selected: placeholder = "Up and Down audition; drag a row out to use it"
			case: if !ready { placeholder = "No waveform available" }
			}
			if len(placeholder) > 0 {
				// Keyed by its words: a centred grid cell keeps the width it first
				// measured, so changed text in the same node is clipped or invisible.
				placeholder_id := ui.text(ctx, placeholder, key=alicorn.key_string(placeholder), size=SIZE_CONTROL,
					style=ui.layout_style(height=24*layout.text_scale), text_style=alicorn.Text_Style{overflow=.Ellipsis},
					color=ui.rgb(DANGER if view.deck == .Load_Failed else INK_2))
				if view.deck == .Load_Failed { _ = alicorn.tooltip(ctx, placeholder) }
				_ = alicorn.grid_cell(ctx, placeholder_id, 0, 0, align_x=.Center, align_y=.Center)
			}
			alicorn.grid_end(ctx)
		}
		zoom_height := GROUP_KEY_HEIGHT*layout.text_scale
		if ui.panel(ctx, key="waveform-zoom-group", width=WAVEFORM_ZOOM_WIDTH, height=zoom_height+2*GROUP_PADDING,
			padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=CLEAR) {
		if ui.row(ctx, key="waveform-zoom-controls", height=zoom_height, align=.Center, clip=true) {
			fitted := !ready || zoom <= 1.001
			waveform_zoom_key(app, ctx, "Zoom out", "waveform-zoom-out", "−", "Zoom out", fitted, zoom/1.25, zoom_height)
			waveform_zoom_key(app, ctx, "Fit waveform", "waveform-zoom-fit", "Fit", "Fit the entire recording", fitted, 1, zoom_height)
			waveform_zoom_key(app, ctx, "Zoom in", "waveform-zoom-in", "+", "Zoom in", !ready || zoom >= 127.999, zoom*1.25, zoom_height)
		}
		}
	}
	render_time_axis(app, ctx, layout)
}

// format_axis_time is for a place along a sound of that length. Drum sounds are
// told apart by milliseconds.
format_axis_time :: proc(seconds, length: f64) -> string {
	if length < 2 { return fmt.tprintf("%.0f ms", max(0, seconds)*1000) }
	return format_audio_time(seconds)
}

// The times at the waveform's ends, under it, and the zoom if there is one.
render_time_axis :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	start, duration := waveform_visible_interval(app)
	ready := waveform_ready(app)
	mark :: proc(ctx: ^ui.UI, key, value: string, width: f32) {
		_ = ui.text(ctx, value, key=key, size=SIZE_LABEL, font=.Monospace, style=ui.layout_style(width=width),
			text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=ui.rgb(INK_2))
	}
	from, zoomed, to := "", "", ""
	if ready {
		length := app.waveform.duration
		from, to = format_axis_time(start, length), format_axis_time(start+duration, length)
		if zoom := waveform_zoom_level(&app.waveform_view); zoom > 1.001 { zoomed = fmt.tprintf("%.1fx", f64(zoom)) }
	}
	scale := layout.text_scale
	if ui.row(ctx, key="waveform-axis", height=layout.axis, gap=8, align=.Center, clip=true) {
		mark(ctx, "waveform-start-time", from, 60*scale)
		if ui.row(ctx, key="waveform-axis-middle", grow=1, height=layout.axis, justify=.Center, clip=true) {
			mark(ctx, "waveform-middle-time", zoomed, 60*scale)
		}
		if ui.row(ctx, key="waveform-axis-end", width=60*scale, height=layout.axis, justify=.End, clip=true) {
			_ = ui.text(ctx, to, key="waveform-end-time", size=SIZE_LABEL, font=.Monospace,
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=ui.rgb(INK_2))
		}
		if ui.panel(ctx, key="waveform-axis-inset", width=WAVEFORM_ZOOM_WIDTH, height=1, fill=CLEAR) {}
	}
}

waveform_peaks :: proc(app: ^App, ctx: ^ui.UI, height: f32, ready: bool) -> alicorn.Node_ID {
	c := ui.canvas(ctx, "waveform-peaks", height=height)
	accent := ui.rgb(WAVE)
	// Leave the stock slider focus outline visible at the outer edge.
	ui.canvas_inset_push(&c, 2, 2)
	ui.rectangle(&c, {0, 0, 1, 1}, ui.rgb(PAPER))
	ui.canvas_inset_pop(&c)
	ui.canvas_inset_push(&c, 8, 8)
	ui.line(&c, {0, 0.5}, {1, 0.5}, {accent.r, accent.g, accent.b, 0.2})
	if ready {
		start, span := waveform_view_fraction(app)
		ui.canvas_waveform(&c, app.waveform.peaks, start, span, accent, 1.25)
	}
	ui.canvas_inset_pop(&c)
	return c.node
}

waveform_playhead :: proc(app: ^App, ctx: ^ui.UI, height: f32, ready: bool) -> alicorn.Node_ID {
	c := ui.canvas(ctx, "waveform-playhead", height=height)
	if !ready { return c.node }
	accent := ui.rgb(PLAY)
	start, duration := waveform_visible_interval(app)
	x := f32((waveform_position(app)-start)/duration)
	if x >= 0 && x <= 1 {
		ui.canvas_inset_push(&c, 8, 4)
		ui.rectangle(&c, {0, 0, x, 1}, {accent.r, accent.g, accent.b, 0.12})
		ui.line(&c, {x, 0}, {x, 1}, accent, 2)
		ui.canvas_inset_pop(&c)
		ui.canvas_inset_push(&c, 8, 5)
		ui.circle(&c, {x, 0}, 3, accent)
		ui.canvas_inset_pop(&c)
	}
	rt := ui.runtime_of(ctx)
	if seek := waveform_seek_node(rt); seek != 0 && alicorn.focused_node(rt) == seek {
		ui.canvas_inset_push(&c, 1, 1)
		corners := [?]ui.Canvas_Point{{0, 0}, {1, 0}, {1, 1}, {0, 1}, {0, 0}}
		ui.polyline(&c, corners[:], ui.rgb(FOCUS), 2)
		ui.canvas_inset_pop(&c)
	}
	return c.node
}

waveform_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	v := &app.waveform_view
	if event.kind == .Cancel {
		v.dragging = false
		v.pending = false
		return
	}
	if event.kind == .Down && target != 0 && target == waveform_seek_node(rt) &&
		(event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY) {
		v.dragging = true
		v.sent = false
	} else if !v.dragging { return }
	if !waveform_ready(app) { v.dragging = false; return }
	info, ok := alicorn.node_info(rt, waveform_seek_node(rt))
	if !ok { v.dragging = false; return }
	fraction := clamp((event.x-info.bounds.x-8)/max(1, info.bounds.w-16), 0, 1)
	if event.kind == .Up {
		waveform_seek(app, fraction, true)
		v.dragging = false
	} else if event.kind == .Down || event.kind == .Move {
		waveform_seek(app, fraction)
		if event.kind == .Down && event.click_count == 2 { toggle_playback(app) }
	}
}

punks_scroll :: proc(app: ^App, window: ui.Application_Context, event: ui.Scroll_Event) {
	if map_scroll(app, window, event) { return }
	waveform_scroll(app, window, event)
}

waveform_scroll :: proc(app: ^App, window: ui.Application_Context, event: ui.Scroll_Event) {
	rt := ui.runtime_of(window)
	v := &app.waveform_view
	if !waveform_ready(app) || v.dragging { return }
	info, ok := alicorn.node_info(rt, waveform_seek_node(rt))
	if !ok || event.x < info.bounds.x || event.x > info.bounds.x+info.bounds.w ||
		event.y < info.bounds.y || event.y > info.bounds.y+info.bounds.h { return }

	delta_y := event.delta_y
	if abs(delta_y) < 0.001 { delta_y = f32(event.ticks_y) }
	if event.modifiers.control || event.modifiers.super {
		if abs(delta_y) < 0.001 { return }
		factor := 1+min(abs(delta_y)*0.15, 0.5)
		zoom := waveform_zoom_level(v)
		if delta_y > 0 { zoom *= factor } else { zoom /= factor }
		anchor := clamp((event.x-info.bounds.x-8)/max(1, info.bounds.w-16), 0, 1)
		waveform_zoom_to(app, zoom, anchor)
	} else {
		delta := event.delta_x
		if event.modifiers.shift || abs(delta) < 0.001 { delta = delta_y }
		if abs(delta) < 0.001 { return }
		waveform_pan_by(app, delta*0.08)
	}
	ui.invalidate(window, "waveform viewport changed")
}
