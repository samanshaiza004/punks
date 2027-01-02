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
	// What to show of the wave: the keys, each as wide as its word, and all of them.
	focus_words: [Wave_Focus]string,
	focus_widths: [Wave_Focus]f32,
	wave_keys_width: f32,
	// The time window's words, and whether the duration fitted.
	time: string,
}

audition_layout :: proc(app: ^App, ctx: ^ui.UI) -> Audition_Layout {
	scale := text_scale(ctx.runtime)
	width := f32(app.viewport_width)-2*DECK_PADDING
	layout := Audition_Layout{
		text_scale=scale,
		header=max(28, 26*scale),
		// Beside it stand two groups of keys, one over the other.
		waveform=max(72, 2*(GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING)+4),
		axis=max(14, 16*scale),
		transport=max(36, 26*scale),
		key_width=36*min(scale, 1.2),
		volume=max(28, 20*scale+2),
	}
	position, duration := f64(0), f64(0)
	if waveform_ready(app) { position, duration = waveform_time(app), app.state.playback.duration }
	layout.time = fmt.tprintf("%s / %s", format_audio_time(position), format_audio_time(duration))
	layout.time_size = SIZE_TIME
	// Four keys, one of them wider, and in a narrow deck Loop as well.
	keys :: proc(key_width: f32, stacked: bool) -> f32 { return 5.4*key_width+5*4 if stacked else 4.4*key_width+4*4 }
	// The keys are sized for the ordinary time, so that they stay put when a
	// longer recording is loaded.
	usual :: "0:00.00 / 0:00.00"
	usual_width := time_window_width(ctx, usual, layout.time_size)
	// What stands by the slider: a word of the state, the label, the figure and the gaps.
	words := ui.text_width(ctx, "Loading", voices[.Figure])+(VOLUME_LABEL_WIDTH+VOLUME_FIELD_WIDTH)*scale+3*8
	beside := f32(16+32+8)+words
	layout.stacked = keys(layout.key_width, false)+usual_width+beside+VOLUME_MIN_WIDTH > width
	// The transport has the width to itself, or shares it with the volume.
	room := width if layout.stacked else width-beside-VOLUME_MIN_WIDTH
	if keys(layout.key_width, layout.stacked)+usual_width > room { layout.key_width, layout.time_size = 32, 15 }
	// The duration goes only when large text or a very long file leaves no
	// other way.
	layout.time_width = time_window_width(ctx, layout.time, layout.time_size)
	if keys(layout.key_width, layout.stacked)+layout.time_width > room {
		layout.time = format_audio_time(position)
		layout.time_width = time_window_width(ctx, layout.time, layout.time_size)
	}
	layout.transport_width = keys(layout.key_width, layout.stacked)+layout.time_width
	layout.volume_width = clamp(width-words, 80, 220) if layout.stacked else clamp(width-layout.transport_width-beside, VOLUME_MIN_WIDTH, 100)
	wave_keys_layout(ctx, &layout, width)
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
time_window_width :: proc(ctx: ^ui.UI, text: string, size: f32) -> f32 {
	return ui.text_width(ctx, text, voices[.Figure], size=size)+2*TIME_PADDING
}

// wave_keys_layout gives every key at least its word. Where that leaves the wave
// too little, the longest word is a shorter one.
wave_keys_layout :: proc(ctx: ^ui.UI, layout: ^Audition_Layout, width: f32) {
	shares := [Wave_Focus]f32{.File=0.76, .Sound=0.94, .Range=1.30}
	each := 46*min(layout.text_scale, 1.4) if layout.stacked else 58*min(layout.text_scale, 1.5)
	layout.focus_words = {.File="File", .Sound="Sound", .Range="Selection"}
	for {
		total := f32(2*GROUP_PADDING)
		for word, focus in layout.focus_words {
			layout.focus_widths[focus] = max(shares[focus]*each, key_fit(ctx, word))
			total += layout.focus_widths[focus]
		}
		layout.wave_keys_width = total
		if width-total-8 >= WAVE_MIN_WIDTH || layout.focus_words[.Range] == "Part" { return }
		layout.focus_words[.Range], shares = "Part", {}
	}
}
WAVE_MIN_WIDTH :: 150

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
