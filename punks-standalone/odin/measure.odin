package main

import "core:fmt"
import "core:time"
import "alicorn:ui"

// What it costs to show a sound playing: how often the app is described, and
// how often what is on screen is composed again, in each second of sound.
Playback_Measure :: struct {
	wanted, playing: bool,
	stage: int,
	started: time.Tick,
	builds, revision, presentations: u64,
}

measure_advance :: proc(app: ^App, window: ui.Application_Context) {
	m := &app.measure
	rt := ui.runtime_of(window)
	switch m.stage {
	case 0:
		if !app.state.ready || app.state.scanning || len(app.window.entries) == 0 { return }
		for row in app.window.entries {
			if row.directory { continue }
			send(app, Command{op="volume", value=0})
			send(app, Command{op="select", id=row.id, index=row.index, listing_revision=app.state.listing_revision, audition=true})
			m.stage = 1
			return
		}
	case 1:
		// After the start, so that loading and drawing the waveform are not in it.
		if app.state.playback.status != "playing" || waveform_position(app) < 1 { return }
		m.started, m.builds, m.revision, m.presentations = time.tick_now(), app.builds, app.revision, rt.presentation_revision
		m.stage = 2
	case 2:
		if app.state.playback.status == "playing" && waveform_position(app) < app.state.playback.duration-1 { return }
		seconds := time.duration_seconds(time.tick_since(m.started))
		fmt.printf("punks_playback seconds %.2f descriptions_per_second %.1f publications_per_second %.1f presentations_per_second %.1f\n",
			seconds, f64(app.builds-m.builds)/seconds, f64(app.revision-m.revision)/seconds,
			f64(rt.presentation_revision-m.presentations)/seconds)
		m.stage = 3
		ui.quit(window)
	}
}
