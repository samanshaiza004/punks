package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Deck_Signal is which side of a comparison the sound in the deck is.
Deck_Signal :: enum { None, Reference, Candidate }

deck_signal :: proc(app: ^App) -> Deck_Signal {
	if !similar_open(app) { return .None }
	path := audition_path(app)
	if len(path) == 0 { return .None }
	if path == app.state.similar.reference { return .Reference }
	return .Candidate if app.state.similar.listed else .None
}

render_audio_deck :: proc(app: ^App, ctx: ^ui.UI) {
	layout := audition_layout(app, ctx)
	if ui.panel(ctx, key=alicorn.key_string("audition-deck"),
		sizing=ui.sizing(height=ui.logical(layout.height)),
		padding=DECK_PADDING, gap=DECK_GAP, clip=true, fill=ui.rgb(BODY), label="Audition") {
		render_deck_header(app, ctx, layout)
		render_waveform(app, ctx, layout)
		if layout.stacked {
			render_transport(app, ctx, layout)
			render_volume(app, ctx, layout)
		} else if ui.row(ctx, key="audition-controls", height=layout.transport, gap=16, align=.Center) {
			render_transport(app, ctx, layout)
			render_volume(app, ctx, layout)
		}
	}
}

AB_KEY_WIDTH :: 30

// render_ab switches the deck between the two sides of a comparison. It keeps
// its place while there is nothing to compare.
render_ab :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	signal := deck_signal(app)
	similar := app.state.similar
	width := AB_KEY_WIDTH*layout.text_scale
	height := layout.header-2*GROUP_PADDING
	candidate := app.state.selected
	keys := [?]Segment{
		{label="A", name="Listen to A", key="deck-a", held=similar.listed && signal == .Reference, disabled=!similar.listed, tip="Play the reference (A)"},
		{label="B", name="Listen to B", key="deck-b", held=signal == .Candidate, disabled=!similar.listed || len(candidate.path) == 0, tip="Play the chosen match (B)"},
	}
	// The one that plays starts again.
	if pressed, _, ok := segments(app, ctx, "deck-ab", keys[:], width, height, .Choice, again=true); ok {
		send(app, Command{op="play_file", path=similar.reference if pressed == 0 else candidate.path})
	}
}

render_deck_header :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	if ui.row(ctx, key="audition-track-info", height=layout.header, gap=10, align=.Center, clip=true, label="audition-track-info") {
		name := app.state.selected.name
		source := app.state.selected.path
		if len(app.state.waveform_file) > 0 && waveform_ready(app) { source = app.state.waveform_file; name = path_basename(source) }
		if app.state.playback.status == "loading" && len(app.state.playback.file) > 0 {
			source = app.state.playback.file
			name = path_basename(source)
		}
		deck := app_audition_view(app).deck
		if deck == .Load_Failed {
			source = app.state.error_file
			name = path_basename(source)
		}
		if len(name) == 0 { name = "Select an audio file" }
		if deck != .Load_Failed { drag_out(app, ctx, source) }
		lamp := ui.rgb(EDGE)
		lamp_opacity := f64(0.45)
		switch deck {
		case .Playing: lamp, lamp_opacity = ui.rgb(PLAY), 1
		case .Paused: lamp, lamp_opacity = ui.rgb(PLAY), 0.55
		case .Loading, .Seeking: lamp, lamp_opacity = ui.rgb(PLAY), 0.75
		case .Load_Failed: lamp, lamp_opacity = ui.rgb(DANGER), 1
		case .Nothing_Selected, .Ready:
		}
		indicator := ui.box(ctx, key=alicorn.key_string("audition-status-indicator"), size=10, fill=lamp, radius=5)
		intent := ui.Motion_Intent.Settle
		if !app.status_indicator_initialized {
			intent = .Snap
			app.status_indicator_initialized = true
		}
		_ = ui.motion(ctx, indicator, ui.Motion_Target{opacity=lamp_opacity, has_opacity=true}, intent)
		render_ab(app, ctx, layout)
		_ = say(ctx, .Title, name, "audition-track-name", grow=1)
		tip := path_plain(source) if len(source) > 0 else name
		if len(source) > 0 && deck != .Load_Failed && ui.can_drag_files(ctx) {
			range := app.waveform_view.range
			tip = fmt.tprintf("%s\n%s", path_plain(source), "Drag it into another application: the whole file, not the part" if range[1] > range[0] else "Drag it into another application")
		}
		_ = alicorn.tooltip(ctx, tip)
		metadata := ""
		if source == app.state.selected.path && len(app.state.selected.format) > 0 {
			metadata = fmt.tprintf("%s  %s", app.state.selected.format, format_bytes(app.state.selected.size))
			if rate := app.state.playback.sample_rate; rate > 0 && waveform_ready(app) {
				metadata = fmt.tprintf("%s  %.1f kHz", metadata, f64(rate)/1000)
			}
		}
		if range := app.waveform_view.range; !layout.stacked && range[1] > range[0] && waveform_ready(app) {
			render_range_fields(app, ctx, RANGE_FIELDS_WIDTH*layout.text_scale, max(24, layout.header-2))
		} else if !layout.stacked {
			_ = say(ctx, .Figure, metadata, "audition-track-metadata", width=184*layout.text_scale)
			if len(metadata) > 0 { _ = alicorn.tooltip(ctx, metadata) }
		}
		// One key for both ways, in one place and size. It says which way the
		// next press goes, also while the last one is still being answered.
		narrow := layout.stacked
		// As wide as the keys beside the waveform, which are under it.
		width := 104*layout.text_scale if narrow else max(144*layout.text_scale, layout.wave_keys_width)
		if exploring_wanted(app) {
			if key_button(app, ctx, "Back to library", "audition-find-similar", width, layout.header, {glyph=.Back, label="Library" if narrow else "Back to library", tip="Back to where you were (S or Esc)"}) {
				close_similar(app)
			}
		} else if key_button(app, ctx, "Find similar", "audition-find-similar", width, layout.header, {glyph=nil if narrow else Maybe(Glyph)(.Similar), label="Find similar", disabled=!can_find_similar(app), tip="Find sounds like this one (S)"}) {
			toggle_similar(app)
		}
	}
}

// The transport keys and, beside them, the time.
render_transport :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	if ui.row(ctx, key="audition-transport", width=layout.transport_width, height=layout.transport,
		gap=4, align=.Center, clip=true, label="audition-transport") {
		width, height := layout.key_width, layout.transport
		selected := len(app.state.selected.id) > 0
		if key_button(app, ctx, "Previous", "audition-previous", width, height, {glyph=.Previous, disabled=!selected, tip="Previous sound (Up)"}) {
			send(app, Command{op="step", delta=-1, audition=true})
		}
		status := app.state.playback.status
		playing := status == "playing"
		name, glyph := "Start", Glyph.Play
		disabled := status == "loading" || (!row_playable(app) && len(app.state.waveform_file) == 0)
		if playing {
			name, glyph, disabled = "Pause", .Pause, false
		} else if status == "paused" {
			disabled = false
		}
		if key_button(app, ctx, name, "audition-start-pause", width*1.4, height, {glyph=glyph, disabled=disabled, tip="Pause (Space)" if playing else "Play (Space)"}, LIT if !disabled else SOLID) {
			toggle_playback(app)
		}
		if key_button(app, ctx, "Stop", "audition-stop", width, height, {glyph=.Stop, disabled=status == "idle", tip="Stop"}) {
			send(app, Command{op="stop"})
		}
		// With nothing selected, the backend steps to the first row.
		if key_button(app, ctx, "Next", "audition-next", width, height, {glyph=.Next, disabled=app.state.total == 0, tip="Next sound (Down)"}) {
			send(app, Command{op="step", delta=1, audition=true})
		}
		// It belongs with these keys, so in a narrow window it stays among them.
		if layout.stacked { render_loop(app, ctx, width, height) }
		render_time_window(app, ctx, layout)
	}
}

render_loop :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	s := settings_now(app)
	if key_button(app, ctx, "Loop", "audition-loop", width, height, {glyph=.Loop, held=s.loop_preview, tip="Play again from the start at the end", kind=.Switch}, SOFT) {
		s.loop_preview = !s.loop_preview
		settings_send(app, s)
	}
}

render_time_window :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	if ui.panel(ctx, key="audition-time-window", width=layout.time_width, height=layout.transport,
		fill=ui.rgb(PAPER), radius=KEY_RADIUS, align=.Center, justify=.Center, clip=true, label="audition-time-window") {
		_ = say(ctx, .Figure, layout.time, "waveform-current-time", width=layout.time_width-2*TIME_PADDING, size=layout.time_size, color=INK)
		duration := app.state.playback.duration if waveform_ready(app) else 0
		position := waveform_time(app) if waveform_ready(app) else 0
		_ = alicorn.tooltip(ctx, fmt.tprintf("%s / %s", format_audio_time(position), format_audio_time(duration)))
	}
}

VOLUME_FIELD_WIDTH :: 70
VOLUME_LABEL_WIDTH :: 24
VOLUME_MIN_WIDTH   :: 48

render_volume :: proc(app: ^App, ctx: ^ui.UI, layout: Audition_Layout) {
	if ui.row(ctx, key="audition-volume-row", height=layout.volume, grow=1, gap=8, align=.Center, justify=.End,
		clip=true, label="audition-volume-row") {
		if !layout.stacked { render_loop(app, ctx, 32, max(28, layout.volume-2)) }
		_ = say(ctx, .Figure, audition_deck_label(app_audition_view(app).deck), "waveform-status", width=0, grow=1)
		_ = say(ctx, .Heading, "VOL", "audition-volume-label", width=VOLUME_LABEL_WIDTH*layout.text_scale)
		volume := app.state.volume
		if ui.slider_f32(ctx, "Volume", &volume, 0, 1, step=0.01, key=alicorn.key_string("audition-volume"),
			height=22, width=layout.volume_width) {
			send(app, Command{op="volume", value=volume})
		}
		change := number_key(ctx, &app.volume_field, "Volume in decibels", "audition-volume-value", volume_db(app.state.volume), volume_options(),
			VOLUME_FIELD_WIDTH*layout.text_scale, max(24, layout.volume-4), "Drag to change, with Shift finely; double-click to type, as -3 dB")
		if change.kind != .None { send(app, Command{op="volume", value=volume_gain(change.value)}) }
	}
}
