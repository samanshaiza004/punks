package main

import "core:math"
import alicorn "alicorn:runtime"
import nf "alicorn:kit/number_field"
import ui "alicorn:ui"

// Numbers that are dragged, stepped or typed. The behaviour is AliKit's; what a
// number means and how it looks is Punks'.

// The softest volume that is still told from silence.
VOLUME_FLOOR_DB :: -60.0

volume_db :: proc(gain: f32) -> f64 {
	if gain <= 0.001 { return VOLUME_FLOOR_DB }
	return max(VOLUME_FLOOR_DB, 20*math.log10(f64(gain)))
}

volume_gain :: proc(db: f64) -> f32 {
	return 0 if db <= VOLUME_FLOOR_DB else f32(math.pow(10, min(db, 0)/20))
}

volume_options :: proc() -> nf.Options {
	return {minimum=VOLUME_FLOOR_DB, maximum=0, step=0.5, per_unit=0.25, decimals=1, unit="dB",
		format=proc(value: f64, options: nf.Options) -> string {
			if value <= VOLUME_FLOOR_DB { return "Silent" }
			plain := options
			plain.format = nil
			return nf.format_value(value, plain)
		}}
}

number_key :: proc(ctx: ^ui.UI, state: ^nf.State, label, key: string, value: f64, options: nf.Options, width, height: f32, tip: string) -> nf.Event {
	field := nf.begin(ctx, state, label, value, options, alicorn.key_string(key), width, height)
	defer nf.end(ctx, field)
	if !field.drawing { return field.event }
	_ = alicorn.tooltip(ctx, tip)
	shape := alicorn.Surface_Shape{kind=.Rounded_Rectangle, corner_radius=KEY_RADIUS}
	well := alicorn.surface_begin(ctx, .Subtle_Surface, key=alicorn.key_string("number-well"), shape=shape,
		style=ui.layout_style(width=width, height=height), fill=ui.rgb(PAPER),
		stroke=alicorn.Paint_Stroke{color=ui.rgb(PLAY if field.dragging else EDGE), width=1}, stroke_placement=.Inside)
	if well != 0 {
		alicorn.surface_end(ctx)
		_ = alicorn.position_child(ctx, well, alicorn.positioned(0, 0))
	}
	_ = say(ctx, .Figure, field.text, "number", color=INK_2 if options.disabled else INK)
	ring := alicorn.surface_begin(ctx, .Focus, key=alicorn.key_string("number-focus"), shape=shape,
		style=ui.layout_style(width=width, height=height), fill=ui.NO_PAINT,
		stroke=alicorn.Paint_Stroke{color=ui.rgb(FOCUS), width=2}, stroke_placement=.Inside)
	if ring != 0 {
		alicorn.surface_end(ctx)
		_ = alicorn.visual_part_attach(ctx, ring, field.node, alicorn.visual_part_core(.Focus_Indicator), .Owner_Focus_Visible)
		_ = alicorn.position_child(ctx, ring, alicorn.positioned(0, 0))
	}
	return field.event
}

RANGE_FIELDS_WIDTH :: 204

// render_range_fields are the two ends of the selection in figures.
render_range_fields :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	v := &app.waveform_view
	first, last := app.waveform.start*1000, (app.waveform.start+app.waveform.duration)*1000
	least := f64(RANGE_LEAST*1000)
	seconds := [?]nf.Unit{{"s", 1000}}
	if ui.row(ctx, key="range-fields", width=width, height=height, gap=6, align=.Center, clip=true) {
		scale := text_scale(ctx.runtime)
		each := (width-12-14*scale)/2
		for name, end in ([2]string{"Selection start", "Selection end"}) {
			if end == 1 { _ = say(ctx, .Note, "to", "range-to", width=14*scale) }
			options := nf.Options{minimum=first, maximum=last, step=1, per_unit=max(0.1, (last-first)/2000), decimals=1, unit="ms", units=seconds[:]}
			if end == 0 { options.maximum = v.range[1]*1000-least } else { options.minimum = v.range[0]*1000+least }
			event := number_key(ctx, &app.range_fields[end], name, "range-start" if end == 0 else "range-end", v.range[end]*1000, options, each, height,
				"Drag to change, with Shift finely; double-click to type, as 250ms or 0.25 s")
			if event.kind == .None { continue }
			v.range[end] = event.value/1000
			if event.kind == .Committed { range_set(app, v.range[0], v.range[1]) }
		}
	}
}

fields_destroy :: proc(app: ^App) {
	nf.destroy(&app.volume_field)
	picking_destroy(&app.picking)
	nf.destroy(&app.lens.longest)
	for &field in app.range_fields { nf.destroy(&field) }
}
