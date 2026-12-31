package main

import "core:fmt"
import "core:math"
import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Candidate keeps the waveform of the chosen match while the deck plays the
// reference, whose waveform takes its place there.
Candidate :: struct {
	file: string,
	duration: f64,
	peaks: [dynamic][2]i16,
}

candidate_follow :: proc(app: ^App) {
	c := &app.candidate
	path := app.state.selected.path
	if len(path) == 0 || c.file == path && len(c.peaks) == len(app.waveform.peaks) { return }
	if app.waveform.file == path && len(app.waveform.peaks) > 0 {
		candidate_clear(c)
		c.file = strings.clone(path)
		c.duration = app.waveform.duration
		append(&c.peaks, ..app.waveform.peaks)
	}
}

candidate_clear :: proc(c: ^Candidate) {
	delete(c.file)
	c.file, c.duration = "", 0
	clear(&c.peaks)
}

candidate_destroy :: proc(c: ^Candidate) {
	candidate_clear(c)
	delete(c.peaks)
}

// Side is one half of the comparison.
Side :: struct {
	letter, name, path, play: string,
	color: u32,
	peaks: [][2]i16,
	duration: f64,
	shape: Map_Shape,
}

// sound_peaks is what the deck, B or a row has of a sound.
@(private="file")
sound_peaks :: proc(app: ^App, path: string) -> (peaks: [][2]i16, duration: f64) {
	if len(path) == 0 { return }
	if app.candidate.file == path && len(app.candidate.peaks) > 0 { return app.candidate.peaks[:], app.candidate.duration }
	if app.waveform.file == path && len(app.waveform.peaks) > 0 { return app.waveform.peaks, app.waveform.duration }
	// Not played yet: its thumbnail will do.
	for row in app.window.entries { if row.path == path { return thumbnail_peaks(row.thumbnail), row.seconds } }
	return
}

comparison_sides :: proc(app: ^App) -> (a, b: Side) {
	similar := app.state.similar
	a = {letter="A", name=path_basename(similar.reference), path=similar.reference, play="Play reference", color=REF,
		peaks=app.reference.peaks, duration=app.reference.duration, shape=similar.reference_shape}
	// Something else has it already while the search is only being asked for.
	if len(a.peaks) == 0 { a.peaks, a.duration = sound_peaks(app, a.path) }
	b = {letter="B", play="Play match", color=CAND}
	// The match that was made the reference is A from then on, and B is still to come.
	if app.state.selected.path != a.path { b.name, b.path = app.state.selected.name, app.state.selected.path }
	b.peaks, b.duration = sound_peaks(app, b.path)
	if map_current(app) {
		for p in app.sound_map.points {
			if map_chosen(app, p) { b.shape = map_shape_of(p) }
		}
	}
	return
}

SIDE_WAVE_HEIGHT :: 72

// Both waveforms share one time scale, so that a longer sound looks longer. It is
// drawn in the column just opened, all of which can be dragged out but its keys.
render_side :: proc(app: ^App, ctx: ^ui.UI, side: Side, longest: f64, wave_height: f32, usable := false) {
	drag_out(app, ctx, side.path)
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key="side-heading", height=max(28, 24*scale), gap=8, align=.Center, clip=true) {
		badge(ctx, side.letter, "side-badge", side.color, scale)
		name := side.name if len(side.name) > 0 else "Choose a match"
		_ = say(ctx, .Strong, name, "side-name", grow=1, color=INK if len(side.name) > 0 else INK_2)
		_ = alicorn.tooltip(ctx, path_plain(side.path) if len(side.path) > 0 else name)
		if usable && key_button(app, ctx, "Use B as reference", "side-use", 44*scale, 28, {label="Use", disabled=len(side.path) == 0, tip="Use B as the reference (R)"}) {
			use_match(app)
		}
		if key_button(app, ctx, side.play, "side-play", 32, 28, {glyph=.Play, disabled=len(side.path) == 0, tip=side.play}, SOFT) {
			send(app, Command{op="play_file", path=side.path})
		}
	}
	if c := ui.canvas(ctx, "side-waveform", height=wave_height); c.open {
		if len(side.peaks) > 0 { _ = ui.motion_travel(ctx, c.node, sound_identity(side.path)) }
		ui.rectangle(&c, {0, 0, 1, 1}, ui.rgb(PAPER))
		ui.canvas_inset_push(&c, 6, 5)
		ui.line(&c, {0, 0.5}, {1, 0.5}, ui.rgb(RULE))
		if len(side.peaks) > 0 && longest > 0 {
			ui.canvas_transform_push(&c, {0, 0}, {f32(side.duration/longest), 1})
			// Before the sound itself is loaded there is only its thumbnail.
			ui.canvas_waveform(&c, side.peaks, 0, 1, ui.rgb(WAVE), 1.25,
				.Bars if len(side.peaks) == THUMBNAIL_BUCKETS else .Continuous)
			ui.canvas_transform_pop(&c)
		}
		ui.canvas_inset_pop(&c)
	}
}

render_side_axis :: proc(ctx: ^ui.UI, longest: f64) {
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key="side-axis", height=16*scale, align=.Center, clip=true) {
		_ = say(ctx, .Tick, "0", "side-axis-start", grow=1)
		_ = say(ctx, .Tick, format_ms(longest*1000) if longest > 0 else "", "side-axis-end")
	}
}

ACTIVE_TIP :: "How long it sounds, without the silence before and after it"

render_measure :: proc(ctx: ^ui.UI, name, key, a, b, difference: string, tip := "", over := [2]bool{}) {
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key=key, height=22*scale, gap=6, align=.Center, clip=true) {
		_ = say(ctx, .Note, name, "measure-name", grow=1)
		if len(tip) > 0 { _ = alicorn.tooltip(ctx, tip) }
		_ = say(ctx, .Figure, a, "measure-a", width=54*scale, color=DANGER if over[0] else INK)
		_ = say(ctx, .Figure, b, "measure-b", width=54*scale, color=DANGER if over[1] else INK)
		_ = say(ctx, .Note, difference, "measure-difference", width=54*scale, color=INK)
	}
}

// difference_word says how B compares with A, or that it hardly differs.
difference_word :: proc(a, b: f64, more, less: string) -> string {
	if a <= 0 || b <= 0 { return "" }
	if max(a, b)/min(a, b) < 1.1 { return "Similar" }
	return more if b > a else less
}

// format_difference goes by the lengths as they are written beside it, so that two
// that read the same do not differ.
format_difference :: proc(a, b: f64) -> string {
	if a <= 0 || b <= 0 { return "" }
	if format_ms(a*1000) == format_ms(b*1000) { return "Same" }
	ms := math.round(b*1000)-math.round(a*1000)
	if ms == 0 { return "Same" }
	sign := "+" if ms > 0 else "−"
	if abs(ms) >= 1000 { return fmt.tprintf("%s%.2f s", sign, abs(ms)/1000) }
	return fmt.tprintf("%s%.0f ms", sign, abs(ms))
}

// format_db writes a level; one over full scale has its sign.
format_db :: proc(db: f64) -> string {
	tenths := math.round(db*10)/10
	if tenths > 0 { return fmt.tprintf("+%.1f", tenths) }
	return fmt.tprintf("−%.1f", -tenths) if tenths < 0 else "0.0"
}

// level_word says which of the two is louder. Half a decibel is not heard.
level_word :: proc(a, b: Map_Shape) -> string {
	if len(a.levels) == 0 || len(b.levels) == 0 { return "" }
	if abs(b.level_db-a.level_db) < 0.5 { return "Similar" }
	return "Louder" if b.level_db > a.level_db else "Quieter"
}

COMPARE_MEASURES :: 7 // with the heading
COMPARE_KEY_HEIGHT :: 30

// What can be done with the chosen match.
render_match_actions :: proc(app: ^App, ctx: ^ui.UI, width, scale: f32, rows: int) {
	if rows == 0 { return }
	b := app.state.selected
	none := len(b.path) == 0
	height := COMPARE_KEY_HEIGHT*scale
	if ui.row(ctx, key="match-actions", height=height, gap=6, align=.Center, clip=true) {
		if key_button(app, ctx, "Use B as reference", "match-use", width-38, height, {label="Use B as reference", disabled=none, tip="Find sounds like B; Back returns to A (R)"}) {
			use_match(app)
		}
		if key_button(app, ctx, "Remove B from favorites" if b.favorite else "Add B to favorites", "match-favorite", 32, height, {glyph=.Star if b.favorite else .Star_Outline, disabled=none, tip="Favorite (F)"}, SOFT) {
			send(app, Command{op="favorite", path=b.path, after=!b.favorite})
		}
	}
	if rows < 2 { return }
	if ui.row(ctx, key="match-actions-more", height=height, gap=6, align=.Center, clip=true) {
		half := (width-6)/2
		if key_button(app, ctx, "Show B in its folder", "match-reveal", half, height, {label="Show in folder", disabled=none, tip="Leave the similar sounds for the folder B is in"}, SOFT) {
			reveal(app, b.path)
		}
		if key_button(app, ctx, "Copy the path of B", "match-copy", half, height, {label="Copy path", disabled=none}, SOFT) {
			_ = ui.clipboard_set(ctx, path_plain(b.path))
		}
	}
}

render_comparison :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	a, b := comparison_sides(app)
	longest := max(a.duration, b.duration)
	scale := text_scale(ctx.runtime)
	heading := max(28, 24*scale)
	// The keys give way first in a low window: R and the row menu do the same.
	fixed := 24+2*(heading+4)+16*scale+COMPARE_MEASURES*22*scale+3*8
	key_line := COMPARE_KEY_HEIGHT*scale+8
	rows := 2
	for rows > 0 && fixed+f32(rows)*key_line+2*44 > height { rows -= 1 }
	if ui.panel(ctx, key="comparison", width=width, height=height, padding=12, gap=8, clip=true, fill=ui.rgb(BODY), label="Comparison") {
		wave := clamp((height-fixed-f32(rows)*key_line)/2, 28, 110)
		if ui.column(ctx, key="side-a", height=wave+heading+4, gap=4) { render_side(app, ctx, a, longest, wave) }
		if ui.column(ctx, key="side-b", height=wave+heading+4, gap=4) { render_side(app, ctx, b, longest, wave) }
		render_side_axis(ctx, longest)
		ms :: proc(shape: Map_Shape, value: f64) -> string { return format_ms(value) if len(shape.levels) > 0 else "–" }
		length :: proc(seconds: f64) -> string { return format_ms(seconds*1000) if seconds > 0 else "" }
		if ui.column(ctx, key="measures", height=COMPARE_MEASURES*22*scale) {
			render_measure(ctx, "", "measure-heading", "A", "B", "B is")
			render_measure(ctx, "Attack", "measure-attack", ms(a.shape, a.shape.attack_ms), ms(b.shape, b.shape.attack_ms),
				difference_word(a.shape.attack_ms, b.shape.attack_ms, "Softer", "Sharper"))
			render_measure(ctx, "Tail", "measure-tail", ms(a.shape, a.shape.tail_ms), ms(b.shape, b.shape.tail_ms),
				difference_word(a.shape.tail_ms, b.shape.tail_ms, "Longer", "Shorter"))
			render_measure(ctx, "Active duration", "measure-active", ms(a.shape, a.shape.active_ms), ms(b.shape, b.shape.active_ms),
				format_difference(a.shape.active_ms/1000, b.shape.active_ms/1000), ACTIVE_TIP)
			render_measure(ctx, "File duration", "measure-length", length(a.duration), length(b.duration),
				format_difference(a.duration, b.duration), "How long the file is, silence included")
			// Still figures and no moving meter: they compare two sounds before either
			// is played, whatever the volume is set to.
			db :: proc(shape: Map_Shape, value: f64) -> string { return format_db(value) if len(shape.levels) > 0 else "–" }
			render_measure(ctx, "Level, dB", "measure-level", db(a.shape, a.shape.level_db), db(b.shape, b.shape.level_db),
				level_word(a.shape, b.shape), "The mean power of the sounding part, in dB below full scale and before the volume. Short sounds seem quieter than long ones of the same level.")
			over :: proc(shape: Map_Shape) -> bool { return math.round(shape.peak_db*10) > 0 }
			render_measure(ctx, "Peak, dB", "measure-peak", db(a.shape, a.shape.peak_db), db(b.shape, b.shape.peak_db),
				"Over" if over(b.shape) else "", "The largest sample in the file. Over 0 dB it distorts at full volume.", {over(a.shape), over(b.shape)})
		}
		render_match_actions(app, ctx, width-24, scale, rows)
	}
}

// Under the map there is room for the two waveforms side by side.
render_comparison_below :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	a, b := comparison_sides(app)
	longest := max(a.duration, b.duration)
	if ui.row(ctx, key="comparison", width=width, height=height, padding=10, gap=12, clip=true, label="Comparison") {
		wave := height-20-max(28, 24*text_scale(ctx.runtime))-4
		if ui.column(ctx, key="side-a", height=height-20, grow=1, gap=4) { render_side(app, ctx, a, longest, wave) }
		if ui.column(ctx, key="side-b", height=height-20, grow=1, gap=4) { render_side(app, ctx, b, longest, wave, usable=true) }
	}
}

// render_exploration is what a search by sound opens beside its results. The map
// appears in the room the results leave; the comparison comes in from the right.
render_exploration :: proc(app: ^App, ctx: ^ui.UI, w: Workspace) {
	if ui.column(ctx, key="chart-pane", width=w.chart, height=-1, clip=true) {
		_ = ui.motion_presence(ctx, ui.current_container(ctx))
		if w.beside {
			render_sound_map(app, ctx, w.chart, w.body)
		} else {
			below := min(COMPARE_BELOW_HEIGHT*text_scale(ctx.runtime), w.body*0.45)
			render_sound_map(app, ctx, w.chart, w.body-below-1)
			rule(ctx, "comparison-rule")
			render_comparison_below(app, ctx, w.chart, below)
		}
	}
	if w.beside {
		if ui.column(ctx, key="comparison-pane", width=w.compare, height=-1, clip=true) {
			_ = ui.motion_presence(ctx, ui.current_container(ctx), {w.compare, 0})
			render_comparison(app, ctx, w.compare, w.body)
		}
	}
}
