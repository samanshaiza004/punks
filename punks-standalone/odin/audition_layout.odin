package main

import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// These bands depend on presentation inputs, never on the current recording,
// transport state, duration, or status message. Results take the space left over.
Audition_Layout :: struct {
	compact: bool,
	text_scale: f32,
	header, waveform, waveform_controls, footer, transport, play_control, volume, gap, height: f32,
}

audition_layout :: proc(app: ^App, ctx: ^ui.UI) -> Audition_Layout {
	observation := alicorn.style_root_accessibility_observation_get(ctx.runtime)
	scale := f32(1)
	if observation.text_scale_known { scale = max(1, observation.text_scale) }
	metrics := alicorn.style_theme_control_metrics(ctx.runtime, app.theme)
	layout := Audition_Layout{
		compact=app.viewport_width < 900,
		text_scale=scale,
		header=max(28, 25.5*scale),
		waveform=WAVEFORM_HEIGHT,
		waveform_controls=max(32, max(metrics.button.minimum_hit_height, 20*scale+2*metrics.button.content_padding_y)),
		footer=max(22, 18*scale+4),
		play_control=max(40*scale, metrics.button.minimum_hit_height),
		transport=max(max(40*scale, metrics.button.minimum_hit_height), max(metrics.button.preferred_height,
			max(metrics.button.minimum_hit_height, 24*scale+2*metrics.button.content_padding_y))),
		volume=max(44, max(metrics.slider.preferred_height,
			max(metrics.slider.minimum_hit_height, 20*scale+2*metrics.slider.content_padding_y))),
		gap=6,
	}
	spacing_reserve := f32(24)
	if layout.compact {
		layout.waveform = 64
		layout.gap = 4
		spacing_reserve = 16
	}
	layout.height = layout.header+layout.waveform+layout.footer+layout.transport+layout.volume+spacing_reserve+4*layout.gap
	return layout
}

waveform_ready :: proc(app: ^App) -> bool {
	return len(app.waveform.peaks) > 0 && app.waveform.duration > 0 && len(app.state.error_file) == 0 &&
		(app.state.playback.status != "loading" || app.state.playback.file == app.waveform.file)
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
	backend := app.state.error
	if backend == app.dismissed_error { backend = "" }
	return audition_view({
		app_error = app.error if len(app.error) > 0 else app.read_error,
		backend_error = backend,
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

dismiss_error :: proc(app: ^App, error: string) {
	next := strings.clone(error)
	delete(app.dismissed_error)
	app.dismissed_error = next
}

// The backend keeps its last error until something is opened or played. Once
// indexing has succeeded, an error from before it must not hide the summary.
errors_adopt :: proc(app: ^App, next: State) {
	if app.state.indexing.active && !next.indexing.active {
		succeeded := len(next.indexing.report.library) > 0
		if succeeded && next.error == app.state.error {
			dismiss_error(app, next.error)
		} else if !succeeded {
			dismiss_error(app, "")
		}
	}
	if next.error != app.dismissed_error { dismiss_error(app, "") }
}
