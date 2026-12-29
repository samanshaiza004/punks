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

toggle_playback :: proc(app: ^App) {
	op := "play"
	if app.state.playback.status == "playing" { op = "pause" }
	if app.state.playback.status == "paused" { op = "resume" }
	send(app, Command{op=op})
}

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

waveform_zoom_button_semantics :: proc(ctx: ^ui.UI, label: string, disabled: bool) {
	states: alicorn.Semantic_States
	actions: alicorn.Semantic_Actions
	if disabled {
		states = alicorn.semantic_states_add(states, .Disabled)
	} else {
		actions = alicorn.semantic_actions_add(actions, .Press)
	}
	_ = alicorn.semantic_description(ctx, .Button, label, states=states, actions=actions)
}

render_waveform :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	v := &app.waveform_view
	ready := waveform_ready(app)
	if ui.column(ctx, key="waveform-layout", height=layout.waveform, gap=2, clip=true) {
		zoom := waveform_zoom_level(v)
		if ui.row(ctx, key="waveform-zoom-controls", height=layout.waveform_controls,
			gap=4, align=.Center, justify=.End, clip=true) {
			zoom_out_disabled := !ready || zoom <= 1.001
			if ui.button(ctx, "-", key=alicorn.key_string("waveform-zoom-out"), width=32,
				height=layout.waveform_controls, state=ui.Button_State{disabled=zoom_out_disabled}, variant=.Quiet) {
				waveform_zoom_to(app, zoom/1.25)
			}
			waveform_zoom_button_semantics(ctx, "Zoom out", zoom_out_disabled)
			_ = alicorn.tooltip(ctx, "Zoom out")
			fit_disabled := !ready || zoom <= 1.001
			if ui.button(ctx, "Fit", key=alicorn.key_string("waveform-zoom-fit"), width=40,
				height=layout.waveform_controls, state=ui.Button_State{disabled=fit_disabled}, variant=.Quiet) {
				waveform_zoom_to(app, 1)
			}
			waveform_zoom_button_semantics(ctx, "Fit waveform", fit_disabled)
			_ = alicorn.tooltip(ctx, "Fit the entire recording")
			zoom_in_disabled := !ready || zoom >= 127.999
			if ui.button(ctx, "+", key=alicorn.key_string("waveform-zoom-in"), width=32,
				height=layout.waveform_controls, state=ui.Button_State{disabled=zoom_in_disabled}, variant=.Quiet) {
				waveform_zoom_to(app, zoom*1.25)
			}
			waveform_zoom_button_semantics(ctx, "Zoom in", zoom_in_disabled)
			_ = alicorn.tooltip(ctx, "Zoom in")
			_ = ui.text(ctx, fmt.tprintf("%.1fx", f64(zoom)), key="waveform-zoom-level",
				style=ui.layout_style(width=56*layout.text_scale), font=.Monospace,
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=alicorn.style_color(ctx, .Muted_Text))
		}
		graph_height := max(1, layout.waveform-layout.waveform_controls-2)
	columns := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	rows := [1]alicorn.Grid_Track{alicorn.grid_fixed(graph_height)}
	if alicorn.grid_begin(ctx, alicorn.key_string("waveform-timeline"), columns[:], rows[:],
		style=ui.layout_style(height=graph_height, clip=true)) != 0 {
		owner := alicorn.container_begin(ctx, .Container, key="waveform-seek-owner", style=ui.layout_style(height=graph_height))
		fraction := waveform_fraction(app) if ready else 0
		result := alicorn.slider_f32(ctx, "Waveform position", fraction, 0, 1,
			key=alicorn.key_string("audition-seek"), style=ui.layout_style(height=graph_height), disabled=!ready)
		view_start, view_duration := waveform_visible_interval(app)
		_ = alicorn.semantic_range_value_text(ctx, fmt.tprintf("%.2f of %.2f seconds",
			view_start+f64(fraction)*view_duration, app.state.playback.duration))
		_ = alicorn.tooltip(ctx, "Click or drag to seek; Ctrl+wheel zooms at the pointer; wheel pans; Fit shows the whole recording; arrows, Home and End seek; Space plays or pauses")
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
		case .Nothing_Selected:
		case: if !ready { placeholder = "No waveform available" }
		}
		if len(placeholder) > 0 {
			// Keyed by its words: a centred grid cell keeps the width it first
			// measured, so changed text in the same node is clipped or invisible.
			placeholder_id := ui.text(ctx, placeholder, key=alicorn.key_string(placeholder), size=14,
				style=ui.layout_style(height=24*layout.text_scale), text_style=alicorn.Text_Style{overflow=.Ellipsis},
				color=alicorn.style_color(ctx, .Muted_Text))
			if view.deck == .Load_Failed { _ = alicorn.tooltip(ctx, placeholder) }
			_ = alicorn.grid_cell(ctx, placeholder_id, 0, 0, align_x=.Center, align_y=.Center)
		}
		alicorn.grid_end(ctx)
	}
	}
	render_time_footer(app, ctx, layout)
}

render_time_footer :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	columns: [4]alicorn.Grid_Track
	count := 2
	columns[0], columns[1] = alicorn.grid_fraction(1), alicorn.grid_fixed(72*layout.text_scale)
	if !layout.compact {
		count = 4
		columns = {alicorn.grid_fraction(1), alicorn.grid_fraction(3),
			alicorn.grid_fixed(72*layout.text_scale), alicorn.grid_fraction(1)}
	}
	rows := [1]alicorn.Grid_Track{alicorn.grid_fixed(layout.footer)}
	if alicorn.grid_begin(ctx, alicorn.key_string("waveform-footer"), columns[:count], rows[:], gap_x=8,
		style=ui.layout_style(height=layout.footer, clip=true)) == 0 { return }
	position, duration := f64(0), f64(0)
	view_start, view_duration := waveform_visible_interval(app)
	if waveform_ready(app) {
		position = waveform_position(app)
		duration = app.state.playback.duration
	}
	numeric := fmt.tprintf("%s / %s", format_audio_time(position), format_audio_time(duration))
	column := 0
	if !layout.compact {
		start := ui.text(ctx, format_audio_time(view_start) if waveform_ready(app) else "0:00.00",
			key="waveform-start-time", size=12, font=.Monospace,
			style=ui.layout_style(height=layout.footer), text_style=alicorn.Text_Style{overflow=.Ellipsis},
			color=alicorn.style_color(ctx, .Muted_Text))
		_ = alicorn.grid_cell(ctx, start, 0, column)
		column += 1
	}
	current := ui.text(ctx, numeric, key="waveform-current-time", size=12, font=.Monospace,
		style=ui.layout_style(height=layout.footer), text_style=alicorn.Text_Style{overflow=.Ellipsis},
		color=alicorn.style_color(ctx, .Muted_Text))
	_ = alicorn.tooltip(ctx, numeric)
	_ = alicorn.grid_cell(ctx, current, 0, column)
	column += 1
	status_id := ui.text(ctx, audition_deck_label(app_audition_view(app).deck), key="waveform-status", size=12,
		style=ui.layout_style(height=layout.footer), text_style=alicorn.Text_Style{overflow=.Ellipsis},
		color=alicorn.style_color(ctx, .Muted_Text))
	_ = alicorn.grid_cell(ctx, status_id, 0, column)
	column += 1
	if !layout.compact {
		end := ui.text(ctx, format_audio_time(view_start+view_duration) if waveform_ready(app) else "0:00.00",
			key="waveform-end-time", size=12, font=.Monospace,
			style=ui.layout_style(height=layout.footer), text_style=alicorn.Text_Style{overflow=.Ellipsis},
			color=alicorn.style_color(ctx, .Muted_Text))
		_ = alicorn.grid_cell(ctx, end, 0, column, align_x=.End)
	}
	alicorn.grid_end(ctx)
}

waveform_accent :: proc(app: ^App, ctx: ^ui.UI) -> alicorn.Color {
	return punks_style_color(ctx, app.style_roles.waveform_peak, alicorn.style_color(ctx, .Accent))
}

waveform_background :: proc(app: ^App, ctx: ^ui.UI) -> alicorn.Color {
	return punks_style_color(ctx, app.style_roles.waveform_quiet, alicorn.style_color(ctx, .Editor_Background))
}

waveform_peaks :: proc(app: ^App, ctx: ^ui.UI, height: f32, ready: bool) -> alicorn.Node_ID {
	c := ui.canvas(ctx, "waveform-peaks", height=height)
	accent := waveform_accent(app, ctx)
	// Leave the stock slider focus outline visible at the outer edge.
	ui.canvas_inset_push(&c, 2, 2)
	ui.rectangle(&c, {0, 0, 1, 1}, waveform_background(app, ctx))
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
	accent := waveform_accent(app, ctx)
	start, duration := waveform_visible_interval(app)
	x := f32((waveform_position(app)-start)/duration)
	if x >= 0 && x <= 1 {
		gold := ui.rgb(0xFFD293)
		ui.canvas_inset_push(&c, 8, 4)
		ui.rectangle(&c, {0, 0, x, 1}, {accent.r, accent.g, accent.b, 0.12})
		ui.line(&c, {x, 0}, {x, 1}, gold, 2)
		ui.canvas_inset_pop(&c)
		ui.canvas_inset_push(&c, 8, 5)
		ui.circle(&c, {x, 0}, 3, gold)
		ui.canvas_inset_pop(&c)
	}
	rt := ui.runtime_of(ctx)
	if seek := waveform_seek_node(rt); seek != 0 && alicorn.focused_node(rt) == seek {
		ui.canvas_inset_push(&c, 1, 1)
		corners := [?]ui.Canvas_Point{{0, 0}, {1, 0}, {1, 1}, {0, 1}, {0, 0}}
		ui.polyline(&c, corners[:], accent)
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
		if delta_y < 0 { zoom *= factor } else { zoom /= factor }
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
