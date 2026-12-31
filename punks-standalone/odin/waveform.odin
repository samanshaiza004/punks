package main

import "core:fmt"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The ordinary slider owns focus, keyboard/AX range actions and drag capture. Inert
// canvases cover its stock presentation: the peaks, and the playhead, which follows
// the sound without being described or drawn again.
Waveform_View :: struct {
	pending, dragging, sent: bool,
	fraction: f32,
	zoom, center_fraction: f32,
	pending_time, sent_time: f64,
	request_id: u64,
	last_send: time.Time,
	// What to fit when a sound is loaded, and the part of this one that the
	// person selected, in seconds of the file.
	focus: Wave_Focus,
	range: [2]f64,
	selecting, selected_now: bool,
	select_from: f64,
}

Wave_Focus :: enum { File, Sound, Range }

// What the core leaves on after a sound when it skips the silence behind it.
SOUND_MARGIN :: 0.15

// wave_extent is what each view fits, in seconds of the file.
wave_extent :: proc(app: ^App, focus: Wave_Focus) -> (from, to: f64, ok: bool) {
	if !waveform_ready(app) { return }
	first, last := app.waveform.start, app.waveform.start+app.waveform.duration
	from, to = first, last
	switch focus {
	case .File:
	case .Sound:
		p := app.state.playback
		pad := max(0.005, 0.04*(p.sound_end-p.sound_start))
		from, to = p.sound_start-pad, p.sound_end+pad
		if p.sound_end <= p.sound_start { return }
	case .Range: from, to = app.waveform_view.range[0], app.waveform_view.range[1]
	}
	from, to = max(from, first), min(to, last)
	return from, to, to > from
}

@(private="file")
wave_extent_view :: proc(app: ^App, focus: Wave_Focus) -> (zoom, center: f32, ok: bool) {
	from, to := wave_extent(app, focus) or_return
	length := app.waveform.duration
	zoom = clamp(f32(length/(to-from)), 1, 128)
	center = clamp(f32(((from+to)/2-app.waveform.start)/length), 0.5/zoom, 1-0.5/zoom)
	return zoom, center, true
}

wave_focus_on :: proc(app: ^App, focus: Wave_Focus) {
	v := &app.waveform_view
	v.focus = focus
	if zoom, center, ok := wave_extent_view(app, focus); ok { v.zoom, v.center_fraction = zoom, center }
}

// wave_focused is whether the view is what that key fits, which it stops being
// when the person zooms or pans.
wave_focused :: proc(app: ^App, focus: Wave_Focus) -> bool {
	zoom, center := wave_extent_view(app, focus) or_return
	start, span := waveform_view_fraction(app)
	return abs(waveform_zoom_level(&app.waveform_view)/zoom-1) < 0.001 && abs(start+span/2-center) < 0.001
}

// wave_view_start shows a newly loaded waveform. File and Sound stay in force from
// one sound to the next; a selection belongs to its own file.
wave_view_start :: proc(app: ^App, another: bool) {
	v := &app.waveform_view
	if another {
		v.range, v.selecting = {}, false
		if v.focus == .Range { v.focus = .File }
	}
	v.zoom, v.center_fraction = 1, 0.5
	wave_focus_on(app, v.focus)
}

RANGE_LEAST :: 0.005

range_set :: proc(app: ^App, from, to: f64) {
	v := &app.waveform_view
	fitted := v.focus == .Range && wave_focused(app, .Range)
	v.range = {min(from, to), max(from, to)}
	if v.range[1]-v.range[0] < RANGE_LEAST { v.range = {} }
	send(app, Command{op="play_selection", path=app.waveform.file, min_seconds=v.range[0], max_seconds=v.range[1]})
	if v.range == {} {
		if v.focus == .Range { wave_focus_on(app, .File) }
		return
	}
	if fitted { wave_focus_on(app, .Range) }
	if app.state.playback.status == "playing" {
		send(app, Command{op="seek", waveform=app.state.waveform, path=app.waveform.file, seconds=v.range[0]})
	}
}

// range_command moves one end of the selection to the playhead, or drops it. It
// is the keyboard's way to what Shift and a drag do.
range_command :: proc(app: ^App, command: alicorn.Action_ID) {
	if !waveform_ready(app) { return }
	range, at := app.waveform_view.range, waveform_position(app)
	switch command {
	case COMMAND_RANGE_START:
		end := range[1]
		if end <= at { end = app.state.playback.sound_end }
		if end <= at { end = app.waveform.start+app.waveform.duration }
		range_set(app, at, end)
	case COMMAND_RANGE_END: range_set(app, range[0] if range[0] < at else 0, at)
	case COMMAND_RANGE_CLEAR: range_set(app, 0, 0)
	}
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

// playhead_source is where the sound is, by the clock of the audio device. Where
// the person drags the playhead to, it is at once.
playhead_source :: proc(app: ^App) -> ui.Motion_Source {
	return playhead_source_at(app, alicorn.runtime_monotonic_now_ns(app.rt))
}

playhead_source_at :: proc(app: ^App, now_ns: u64) -> ui.Motion_Source {
	if app.waveform_view.pending { return {position=app.waveform_view.pending_time} }
	p := app.state.playback
	source := ui.Motion_Source{position=p.position, rate=1, first=p.play_start, last=p.play_end, loops=p.repeats}
	if p.heard_at != 0 {
		// What is still on its way to the device is not counted back.
		source.playing, source.age_ns = p.status == "playing", max(0, i64(now_ns)+app.clock_ahead_ns-p.heard_at)
	}
	return source
}

waveform_position :: proc(app: ^App) -> f64 { return alicorn.motion_source_value(playhead_source(app)) }

// waveform_time is the position as the figures have it. It changes with a tick of
// the timer and not with the moment of the description.
waveform_time :: proc(app: ^App) -> f64 { return alicorn.motion_source_value(playhead_source_at(app, app.time_now_ns)) }

waveform_fraction :: proc(app: ^App) -> f32 {
	view_start, view_duration := waveform_visible_interval(app)
	if view_duration <= 0 { return 0 }
	return clamp(f32((waveform_time(app)-view_start)/view_duration), 0, 1)
}

// zoom_step answers the zoom keys: +1 goes in, -1 out, and 0 shows everything. It
// is the map's where there is one, and else the waveform's.
zoom_step :: proc(app: ^App, way: int) {
	if app.state.similar.listed && app.workspace.map_fits {
		if way == 0 { map_fit(app); return }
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

WAVE_FADE :: 0.035
ZOOM_KEY_WIDTH :: 30
FOCUS_KEY_WIDTH :: 58
focus_key_share := [Wave_Focus]f32{.File=0.76, .Sound=0.94, .Range=1.30}

// wave_keys_width gives way to the waveform where the deck is narrow.
wave_keys_width :: proc(layout: Audition_Layout) -> f32 {
	if layout.stacked { return group_width(3, 46*min(layout.text_scale, 1.4)) }
	return group_width(3, FOCUS_KEY_WIDTH*min(layout.text_scale, 1.5))
}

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
			_ = alicorn.tooltip(ctx, "Click or drag to seek; Ctrl+wheel up zooms in at the pointer; wheel pans; Shift+drag selects a part, Shift+click selects nothing; arrows, Home and End seek; Space plays or pauses")
			// The slider moves with every drag, also one that selects.
			if result.activated && !v.selecting && !v.selected_now { waveform_seek(app, result.value) }
			v.selected_now = false
			alicorn.container_end(ctx)
			_ = alicorn.grid_cell(ctx, owner, 0, 0)
			peaks := waveform_peaks(app, ctx, graph_height, ready)
			_ = alicorn.grid_cell(ctx, peaks, 0, 0)
			head := waveform_playhead(app, ctx, graph_height, ready)
			_ = alicorn.grid_cell(ctx, head, 0, 0)
			if focused := waveform_focus(ctx, graph_height); focused != 0 { _ = alicorn.grid_cell(ctx, focused, 0, 0) }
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
				placeholder_id := say(ctx, .Body, placeholder, placeholder, height=24*layout.text_scale, color=DANGER if view.deck == .Load_Failed else INK_2)
				if view.deck == .Load_Failed { _ = alicorn.tooltip(ctx, placeholder) }
				_ = alicorn.grid_cell(ctx, placeholder_id, 0, 0, align_x=.Center, align_y=.Center)
			}
			alicorn.grid_end(ctx)
		}
		zoom_height := GROUP_KEY_HEIGHT*layout.text_scale
		fitted := !ready || zoom <= 1.001
		keys := [?]Segment{
			{label="−", name="Zoom out", key="waveform-zoom-out", tip="Zoom out", disabled=fitted},
			{label="Fit", name="Fit waveform", key="waveform-zoom-fit", tip="Fit the entire recording", disabled=fitted},
			{label="+", name="Zoom in", key="waveform-zoom-in", tip="Zoom in", disabled=!ready || zoom >= 127.999},
		}
		_, _, sounds := wave_extent(app, .Sound)
		_, _, ranged := wave_extent(app, .Range)
		views := [Wave_Focus]Segment{
			.File = {label="File", name="View the file", key="waveform-view-file", tip="Show the whole recording", disabled=!ready},
			.Sound = {label="Sound", name="View the sound", key="waveform-view-sound", tip="Fit the sound, without the silence around it, here and in the next files", disabled=!sounds},
			.Range = {label="Selection", name="View the selection", key="waveform-view-range", tip="Fit the part you selected. Shift+drag selects one, or [ and ] at the playhead; \\ drops it", disabled=!ranged},
		}
		choices: [3]Segment
		for view, focus in views {
			choices[int(focus)] = view
			// By the length of their words.
			choices[int(focus)].width = focus_key_share[focus]*(wave_keys_width(layout)-2*GROUP_PADDING)/3
			choices[int(focus)].held = !view.disabled && wave_focused(app, focus)
		}
		// One choice at most: where they show the same, the one asked for.
		if choices[int(v.focus)].held { for &k, i in choices { k.held = i == int(v.focus) } }
		width := wave_keys_width(layout)
		if ui.column(ctx, key="waveform-keys", width=width, height=graph_height, gap=4, justify=.Center) {
			key_width := (width-2*GROUP_PADDING)/3
			if pressed, _, ok := segments(app, ctx, "waveform-view-group", choices[:], key_width, zoom_height, .Choice); ok {
				wave_focus_on(app, Wave_Focus(pressed))
			}
			if pressed, _, ok := segments(app, ctx, "waveform-zoom-group", keys[:], key_width, zoom_height, .Action); ok {
				waveform_zoom_to(app, [3]f32{zoom/1.25, 1, zoom*1.25}[pressed])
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
		_ = say(ctx, .Tick, value, key, width=width)
	}
	from, zoomed, to := "", "", ""
	if ready {
		length := app.waveform.duration
		from, to = format_axis_time(start, length), format_axis_time(start+duration, length)
		if zoom := waveform_zoom_level(&app.waveform_view); zoom > 1.001 { zoomed = fmt.tprintf("%.1fx", f64(zoom)) }
		if range := app.waveform_view.range; range[1] > range[0] {
			zoomed = fmt.tprintf("%s to %s", format_axis_time(range[0], length), format_axis_time(range[1], length))
		}
	}
	scale := layout.text_scale
	if ui.row(ctx, key="waveform-axis", height=layout.axis, gap=8, align=.Center, clip=true) {
		mark(ctx, "waveform-start-time", from, 60*scale)
		if ui.row(ctx, key="waveform-axis-middle", grow=1, height=layout.axis, justify=.Center, clip=true) {
			_ = say(ctx, .Tick, zoomed, "waveform-middle-time")
		}
		if ui.row(ctx, key="waveform-axis-end", width=60*scale, height=layout.axis, justify=.End, clip=true) {
			_ = say(ctx, .Tick, to, "waveform-end-time")
		}
		if ui.panel(ctx, key="waveform-axis-inset", width=wave_keys_width(layout), height=1, fill=CLEAR) {}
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
		// An end fades where the sound goes on past it.
		before, after := start > 0.0005, start+span < 0.9995
		if before { ui.canvas_gradient_push(&c, {0, 0}, {WAVE_FADE, 0}, {{1, 1, 1, 0}, {1, 1, 1, 1}}) }
		if after { ui.canvas_gradient_push(&c, {1, 0}, {1-WAVE_FADE, 0}, {{1, 1, 1, 0}, {1, 1, 1, 1}}) }
		ui.canvas_waveform(&c, app.waveform.peaks, start, span, accent, 1.25)
		if after { ui.canvas_gradient_pop(&c) }
		if before { ui.canvas_gradient_pop(&c) }
		wave_marks(app, &c)
	}
	ui.canvas_inset_pop(&c)
	return c.node
}

// wave_marks shows what is played of the file: a line where the sound was found
// to end, the silence behind it dimmed when it is skipped, and the selection.
@(private="file")
wave_marks :: proc(app: ^App, c: ^ui.Canvas) {
	start, duration := waveform_visible_interval(app)
	place :: proc(seconds, start, duration: f64) -> f32 { return clamp(f32((seconds-start)/duration), 0, 1) }
	shade := ui.rgb(PAPER)
	shade.a = 0.72
	if range := app.waveform_view.range; range[1] > range[0] {
		from, to := place(range[0], start, duration), place(range[1], start, duration)
		if from > 0 { ui.rectangle(c, {0, 0, from, 1}, shade) }
		if to < 1 { ui.rectangle(c, {to, 0, 1-to, 1}, shade) }
		edge := ui.rgb(FOCUS)
		if from > 0 { ui.line(c, {from, 0}, {from, 1}, edge, 1) }
		if to < 1 && to > 0 { ui.line(c, {to, 0}, {to, 1}, edge, 1) }
		return
	}
	end := app.state.playback.sound_end
	last := app.waveform.start+app.waveform.duration
	if end <= 0 || last-end < 2*SOUND_MARGIN { return }
	edge := ui.rgb(INK_2)
	edge.a = 0.6
	if settings_now(app).skip_silence {
		stop := place(end+SOUND_MARGIN, start, duration)
		if stop < 1 {
			ui.rectangle(c, {stop, 0, 1-stop, 1}, shade)
			if stop > 0 { ui.line(c, {stop, 0}, {stop, 1}, edge, 1) }
		}
	} else if at := place(end, start, duration); at > 0 && at < 1 {
		ui.line(c, {at, 0.86}, {at, 1}, edge, 1)
	}
}

// waveform_playhead is two drawings as wide as the waveform that end at the
// playhead: what was heard, tinted, and the line. They move under a clip.
waveform_playhead :: proc(app: ^App, ctx: ^ui.UI, height: f32, ready: bool) -> alicorn.Node_ID {
	start, duration := waveform_visible_interval(app)
	source := playhead_source(app)
	play := ui.rgb(PLAY)
	stack := alicorn.container_begin(ctx, .Container, key="waveform-heads", style=ui.layout_style(height=height))
	for key, index in ([2]string{"waveform-heard", "waveform-playhead"}) {
		// The line is let out a little, or it would be halved at the ends.
		out := f32(4*index)
		edge := 8-out
		row := alicorn.container_begin(ctx, .Container, key=alicorn.key_string(fmt.tprintf("%s-row", key)), style=ui.layout_style(.Row, height=height))
		_ = alicorn.container_begin(ctx, .Container, key="lane", style=ui.layout_style(height=height, grow=1, clip=true))
		c := ui.canvas(ctx, key, height=height)
		if ready && duration > 0 {
			ui.canvas_inset_push(&c, out, 4)
			if index == 0 {
				// Most of all just behind the playhead.
				ui.canvas_gradient_push(&c, {0, 0}, {1, 0}, {{1, 1, 1, 0.3}, {1, 1, 1, 0.45}, {1, 1, 1, 1}})
				ui.rectangle(&c, {0, 0, 1, 1}, {play.r, play.g, play.b, 0.20})
				ui.canvas_gradient_pop(&c)
			} else {
				ui.line(&c, {0, 0}, {0, 1}, play, 2)
			}
			ui.canvas_inset_pop(&c)
			if index == 1 {
				ui.canvas_inset_push(&c, out, 5)
				ui.circle(&c, {0, 0}, 3, play)
				ui.canvas_inset_pop(&c)
			}
			if index == 0 {
				_ = ui.motion_follow(ctx, c.node, source, start+duration, start+2*duration)
			} else {
				_ = ui.motion_follow(ctx, c.node, source, start, start+duration, inset=out)
			}
		}
		alicorn.container_end(ctx)
		space(ctx, "edge", width=edge, height=height)
		alicorn.container_end(ctx)
		_ = alicorn.position_child(ctx, row, alicorn.positioned(edge, 0, width_mode=.Fill_Available))
	}
	alicorn.container_end(ctx)
	return stack
}

waveform_focus :: proc(ctx: ^ui.UI, height: f32) -> alicorn.Node_ID {
	rt := ui.runtime_of(ctx)
	if seek := waveform_seek_node(rt); seek == 0 || alicorn.focused_node(rt) != seek { return 0 }
	c := ui.canvas(ctx, "waveform-focus", height=height)
	ui.canvas_inset_push(&c, 1, 1)
	corners := [?]ui.Canvas_Point{{0, 0}, {1, 0}, {1, 1}, {0, 1}, {0, 0}}
	ui.polyline(&c, corners[:], ui.rgb(FOCUS), 2)
	ui.canvas_inset_pop(&c)
	return c.node
}

waveform_pointer :: proc(app: ^App, rt: ^alicorn.Runtime, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	v := &app.waveform_view
	if event.kind == .Cancel {
		v.dragging = false
		v.selecting = false
		v.pending = false
		return
	}
	if event.kind == .Down && target != 0 && target == waveform_seek_node(rt) &&
		(event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY) {
		v.dragging = true
		v.sent = false
		v.selecting = event.modifiers.shift
	} else if !v.dragging { return }
	if !waveform_ready(app) { v.dragging, v.selecting = false, false; return }
	info, ok := alicorn.node_info(rt, waveform_seek_node(rt))
	if !ok { v.dragging = false; return }
	fraction := clamp((event.x-info.bounds.x-8)/max(1, info.bounds.w-16), 0, 1)
	if v.selecting {
		view_start, view_duration := waveform_visible_interval(app)
		at := view_start+f64(fraction)*view_duration
		#partial switch event.kind {
		case .Down: v.select_from = at
		case .Move: v.range = {min(at, v.select_from), max(at, v.select_from)}
		case .Up:
			range_set(app, v.select_from, at)
			v.selecting, v.dragging, v.selected_now = false, false, true
		}
	} else if event.kind == .Up {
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
