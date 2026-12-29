package main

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

comparison_sides :: proc(app: ^App) -> (a, b: Side) {
	similar := app.state.similar
	a = {letter="A", name=path_basename(similar.reference), path=similar.reference, play="Play reference", color=REF,
		peaks=app.reference.peaks, duration=app.reference.duration, shape=similar.reference_shape}
	b = {letter="B", name=app.state.selected.name, path=app.state.selected.path, play="Play match", color=CAND}
	if len(b.path) > 0 && app.candidate.file == b.path {
		b.peaks, b.duration = app.candidate.peaks[:], app.candidate.duration
	}
	if map_current(app) {
		for p in app.sound_map.points {
			if i64(p.index) == app.state.selected_index { b.shape = {p.attack_ms, p.tail_ms, p.levels} }
		}
	}
	return
}

SIDE_WAVE_HEIGHT :: 72

// Both waveforms share one time scale, so that a longer sound looks longer.
render_side :: proc(app: ^App, ctx: ^ui.UI, side: Side, longest: f64, wave_height: f32) {
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key="side-heading", height=max(28, 24*scale), gap=8, align=.Center, clip=true) {
		badge(ctx, side.letter, "side-badge", side.color, scale)
		name := side.name if len(side.name) > 0 else "Choose a match"
		_ = ui.text(ctx, name, key="side-name", size=SIZE_CONTROL, style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700}, color=ui.rgb(INK if len(side.name) > 0 else INK_2))
		_ = alicorn.tooltip(ctx, side.path if len(side.path) > 0 else name)
		if key_button(app, ctx, side.play, "side-play", 32, 28, {glyph=.Play, quiet=true, disabled=len(side.path) == 0, tip=side.play}) {
			send(app, Command{op="play_file", path=side.path})
		}
	}
	if c := ui.canvas(ctx, "side-waveform", height=wave_height); c.open {
		ui.rectangle(&c, {0, 0, 1, 1}, ui.rgb(PAPER))
		ui.canvas_inset_push(&c, 6, 5)
		ui.line(&c, {0, 0.5}, {1, 0.5}, ui.rgb(RULE))
		if len(side.peaks) > 0 && longest > 0 {
			ui.canvas_transform_push(&c, {0, 0}, {f32(side.duration/longest), 1})
			ui.canvas_waveform(&c, side.peaks, 0, 1, ui.rgb(WAVE), 1.25)
			ui.canvas_transform_pop(&c)
		}
		ui.canvas_inset_pop(&c)
	}
}

render_side_axis :: proc(ctx: ^ui.UI, longest: f64) {
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key="side-axis", height=16*scale, align=.Center, clip=true) {
		_ = ui.text(ctx, "0", key="side-axis-start", size=SIZE_LABEL, font=.Monospace, color=ui.rgb(INK_2), style=ui.layout_style(grow=1))
		_ = ui.text(ctx, format_length(longest), key="side-axis-end", size=SIZE_LABEL, font=.Monospace, color=ui.rgb(INK_2))
	}
}

render_measure :: proc(ctx: ^ui.UI, name, key, a, b: string) {
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key=key, height=22*scale, gap=8, align=.Center, clip=true) {
		_ = ui.text(ctx, name, key="measure-name", size=SIZE_META, color=ui.rgb(INK_2), style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		_ = ui.text(ctx, a, key="measure-a", size=SIZE_META, font=.Monospace, color=ui.rgb(INK), style=ui.layout_style(width=64*scale))
		_ = ui.text(ctx, b, key="measure-b", size=SIZE_META, font=.Monospace, color=ui.rgb(INK), style=ui.layout_style(width=64*scale))
	}
}

render_comparison :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	a, b := comparison_sides(app)
	longest := max(a.duration, b.duration)
	scale := text_scale(ctx.runtime)
	if ui.panel(ctx, key="comparison", width=width, height=height, padding=12, gap=8, clip=true, fill=ui.rgb(BODY), label="Comparison") {
		wave := clamp((height-24-2*28*scale-16*scale-3*22*scale-24*scale-8*7)/2, 32, 120)
		if ui.column(ctx, key="side-a", height=wave+max(28, 24*scale)+4, gap=4) { render_side(app, ctx, a, longest, wave) }
		if ui.column(ctx, key="side-b", height=wave+max(28, 24*scale)+4, gap=4) { render_side(app, ctx, b, longest, wave) }
		render_side_axis(ctx, longest)
		ms :: proc(shape: Map_Shape, value: f64) -> string { return format_ms(value) if len(shape.levels) > 0 else "–" }
		if ui.column(ctx, key="measures", height=4*22*scale) {
			render_measure(ctx, "", "measure-heading", "A", "B")
			render_measure(ctx, "Attack", "measure-attack", ms(a.shape, a.shape.attack_ms), ms(b.shape, b.shape.attack_ms))
			render_measure(ctx, "Tail", "measure-tail", ms(a.shape, a.shape.tail_ms), ms(b.shape, b.shape.tail_ms))
			render_measure(ctx, "Length", "measure-length", format_length(a.duration), format_length(b.duration))
		}
	}
}

// Under the map there is room for the two waveforms side by side.
render_comparison_below :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	a, b := comparison_sides(app)
	longest := max(a.duration, b.duration)
	if ui.row(ctx, key="comparison", width=width, height=height, padding=10, gap=12, clip=true, label="Comparison") {
		wave := height-20-max(28, 24*text_scale(ctx.runtime))-4
		if ui.column(ctx, key="side-a", height=height-20, grow=1, gap=4) { render_side(app, ctx, a, longest, wave) }
		if ui.column(ctx, key="side-b", height=height-20, grow=1, gap=4) { render_side(app, ctx, b, longest, wave) }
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
