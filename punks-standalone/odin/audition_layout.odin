package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

DECK_PADDING :: 10
DECK_GAP :: 4

// main_width is what is left of the window beside the sidebar.
main_width :: proc(app: ^App) -> f32 { return app.workspace.main }

// These bands depend on presentation inputs, never on the current recording,
// transport state, duration, or status message. Results take the space left over.
Audition_Layout :: struct {
	// Stacked puts the volume below the transport, for a narrow deck.
	stacked: bool,
	text_scale: f32,
	header, waveform, axis, transport, transport_width, key_width, time_width, time_size, volume, volume_width, height: f32,
	// The time window's words, and whether the duration fitted.
	time: string,
}

audition_layout :: proc(app: ^App, ctx: ^ui.UI) -> Audition_Layout {
	scale := text_scale(ctx.runtime)
	width := f32(app.viewport_width)-2*DECK_PADDING
	layout := Audition_Layout{
		stacked=width < 560*scale,
		text_scale=scale,
		header=max(28, 26*scale),
		// Beside it stand two groups of keys, one over the other.
		waveform=max(72, 2*(GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING)+4),
		axis=max(14, 16*scale),
		transport=max(36, 26*scale),
		key_width=36*min(scale, 1.2),
		volume=max(28, 20*scale+2),
		volume_width=100,
	}
	position, duration := f64(0), f64(0)
	if waveform_ready(app) { position, duration = waveform_position(app), app.state.playback.duration }
	layout.time = fmt.tprintf("%s / %s", format_audio_time(position), format_audio_time(duration))
	layout.time_size = SIZE_TIME
	// Four keys, one of them wider, and in a narrow deck Loop as well.
	keys :: proc(key_width: f32, stacked: bool) -> f32 { return 5.4*key_width+5*4 if stacked else 4.4*key_width+4*4 }
	// The keys are sized for the ordinary time, so that they stay put when a
	// longer recording is loaded.
	usual :: "0:00.00 / 0:00.00"
	if keys(layout.key_width, layout.stacked)+time_window_width(ctx.runtime, usual, layout.time_size*scale) > width {
		layout.key_width, layout.time_size = 32, 15
	}
	// The duration goes only when large text or a very long file leaves no
	// other way.
	layout.time_width = time_window_width(ctx.runtime, layout.time, layout.time_size*scale)
	if keys(layout.key_width, layout.stacked)+layout.time_width > width {
		layout.time = format_audio_time(position)
		layout.time_width = time_window_width(ctx.runtime, layout.time, layout.time_size*scale)
	}
	layout.transport_width = keys(layout.key_width, layout.stacked)+layout.time_width
	// The status word, label, percentage and gaps come before the slider.
	if !layout.stacked { layout.volume_width = clamp(width-layout.transport_width-16-40-150*scale, 48, 100) }
	if layout.stacked { layout.volume_width = max(80, min(220, width-150*scale)) }
	layout.height = 2*DECK_PADDING+layout.header+layout.waveform+layout.axis+layout.transport+3*DECK_GAP
	if layout.stacked { layout.height += layout.volume+DECK_GAP }
	return layout
}

waveform_ready :: proc(app: ^App) -> bool {
	return len(app.waveform.peaks) > 0 && app.waveform.duration > 0 && len(app.state.error_file) == 0 &&
		(app.state.playback.status != "loading" || app.state.playback.file == app.waveform.file)
}

TIME_PADDING :: 10

// The time window is as wide as its figures.
time_window_width :: proc(rt: ^alicorn.Runtime, text: string, size: f32) -> f32 {
	return text_width(rt, text, size, 400, .Monospace)+2*TIME_PADDING
}

text_width :: proc(rt: ^alicorn.Runtime, text: string, size, weight: f32, font := alicorn.Font_Role.UI) -> f32 {
	run, ok := alicorn.runtime_text_run_build(rt, text, size=size, font=font, font_weight=weight, overflow=.Ellipsis)
	if !ok { return f32(len(text))*size*0.62 }
	defer alicorn.text_run_destroy(&run)
	return f32(int(run.width)+2)
}

// Audition_Deck is the one thing the deck is saying.
Audition_Deck :: enum { Nothing_Selected, Ready, Loading, Seeking, Playing, Paused, Load_Failed }

Audition_Facts :: struct {
	app_error, backend_error, audio_error, error_file, playback: string,
	has_file, seeking: bool,
}

// Each problem has one place: failure belongs to the file in the deck, notice
// to the audio output, message to the status line.
Audition_View :: struct {
	deck: Audition_Deck,
	failure, notice, message: string,
}

// audition_view alone decides which of the errors and states wins.
audition_view :: proc(facts: Audition_Facts) -> (view: Audition_View) {
	view.notice = facts.audio_error
	backend := facts.backend_error
	// A backend without a device refuses every Play with its audio error.
	if backend == facts.audio_error { backend = "" }
	if len(facts.error_file) > 0 && len(backend) > 0 {
		view.failure, backend = backend, ""
	}
	view.message = facts.app_error if len(facts.app_error) > 0 else backend
	switch {
	case len(view.failure) > 0: view.deck = .Load_Failed
	case facts.seeking: view.deck = .Seeking
	case facts.playback == "loading": view.deck = .Loading
	case facts.playback == "playing": view.deck = .Playing
	case facts.playback == "paused": view.deck = .Paused
	case facts.has_file: view.deck = .Ready
	case: view.deck = .Nothing_Selected
	}
	return
}

app_audition_view :: proc(app: ^App) -> Audition_View {
	return audition_view({
		app_error = app.error if len(app.error) > 0 else app.read_error,
		backend_error = app.state.error,
		audio_error = app.state.audio_error,
		error_file = app.state.error_file,
		playback = app.state.playback.status,
		has_file = (len(app.state.selected.id) > 0 && !app.state.selected.directory) || len(app.state.waveform_file) > 0,
		seeking = app.waveform_view.pending && waveform_ready(app),
	})
}

audition_deck_label :: proc(deck: Audition_Deck) -> string {
	switch deck {
	case .Seeking: return "Seeking"
	case .Loading: return "Loading"
	case .Playing: return "Playing"
	case .Paused: return "Paused"
	case .Nothing_Selected, .Ready, .Load_Failed:
	}
	return ""
}
