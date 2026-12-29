package main

import "core:fmt"
import "core:math"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The map places every match by two measurements of the sound itself: how fast
// it starts and how long it fades. Position is never adjusted to look better, so
// sounds that measure alike lie on top of each other; the closest match is drawn
// and the others shrink to dots.
//
// It is one drawing and takes the pointer by position. The ranked list beside it
// is its keyboard and screen reader equal: both choose the same match.

MAP_MARGIN :: 40
MAP_REACH :: 24 // how near a click must be to choose a sound
MAP_GLYPH :: [2]f32{26, 20}
MAP_DOT :: 2.5

Map_Shape :: struct {
	attack_ms, tail_ms: f64,
	levels: []u8,
}

Map_Point :: struct {
	index: int,
	id, name: string,
	attack_ms, tail_ms: f64,
	levels: []u8,
}

Sound_Map :: struct {
	v: u32,
	listing_revision: u64,
	points: []Map_Point,
}

// Map_Range is what the axes cover, in milliseconds.
Map_Range :: struct { attack, tail: [2]f64 }

ATTACK_FLOOR :: 0.25
TAIL_FLOOR :: 5.0

map_range :: proc(app: ^App) -> (r: Map_Range, ok: bool) {
	grow :: proc(range: ^[2]f64, value, floor: f64) {
		v := max(value, floor)
		if range[0] == 0 { range^ = {v, v}; return }
		range^ = {min(range[0], v), max(range[1], v)}
	}
	// Never less than two octaves, so that a set of near-equal sounds looks it.
	settle :: proc(range: ^[2]f64) {
		if range[1]/range[0] >= 4 { return }
		middle := math.sqrt(range[0]*range[1])
		range^ = {middle/2, middle*2}
	}
	for p in app.sound_map.points {
		grow(&r.attack, p.attack_ms, ATTACK_FLOOR)
		grow(&r.tail, p.tail_ms, TAIL_FLOOR)
	}
	if shape := app.state.similar.reference_shape; len(shape.levels) > 0 {
		grow(&r.attack, shape.attack_ms, ATTACK_FLOOR)
		grow(&r.tail, shape.tail_ms, TAIL_FLOOR)
	}
	if r.attack[0] == 0 { return }
	settle(&r.attack)
	settle(&r.tail)
	return r, true
}

// map_position is where a sound lies on a map of that size: sharper to the
// right, longer higher up, both by ratio.
map_position :: proc(r: Map_Range, attack_ms, tail_ms: f64, size: [2]f32) -> [2]f32 {
	along :: proc(value, floor: f64, range: [2]f64) -> f32 {
		return f32(math.ln(max(value, floor)/range[0])/math.ln(range[1]/range[0]))
	}
	x := 1-along(attack_ms, ATTACK_FLOOR, r.attack)
	y := 1-along(tail_ms, TAIL_FLOOR, r.tail)
	return {MAP_MARGIN+x*max(0, size.x-2*MAP_MARGIN), MAP_MARGIN+y*max(0, size.y-2*MAP_MARGIN)}
}

// map_pick is the sound nearest to a place on the map. Of sounds in one place it
// is the closest match, which is the one drawn.
map_pick :: proc(app: ^App, at, size: [2]f32) -> (point: Map_Point, ok: bool) {
	r := map_range(app) or_return
	best := f32(MAP_REACH*MAP_REACH)
	for p in app.sound_map.points {
		d := map_position(r, p.attack_ms, p.tail_ms, size)-at
		if square := d.x*d.x+d.y*d.y; square < best { best, point, ok = square, p, true }
	}
	return
}

map_node :: proc(rt: ^alicorn.Runtime) -> alicorn.Node_ID {
	node, _ := alicorn.node_by_key(rt, alicorn.key_string("sound-map"), .Custom_Surface)
	return node
}

map_current :: proc(app: ^App) -> bool {
	return app.sound_map.listing_revision == app.state.listing_revision
}

// map_pointer shows the sound under the pointer and chooses it when pressed.
map_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	hover := -1
	if app.state.similar.listed && !shifting(app) && target == 0 && map_current(app) {
		rt := ui.runtime_of(window)
		info, found := alicorn.node_info(rt, map_node(rt))
		b := info.bounds
		if found && event.x >= b.x && event.x < b.x+b.w && event.y >= b.y && event.y < b.y+b.h {
			point, near := map_pick(app, {event.x-b.x, event.y-b.y}, {b.w, b.h})
			if near { hover = point.index }
			primary := event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY
			if near && event.kind == .Down && primary {
				send(app, Command{op="select", id=point.id, index=point.index,
					listing_revision=app.sound_map.listing_revision, audition=true})
				app.keyboard_selection = true // bring its row into view
			}
		}
	}
	if hover != app.map_hover {
		app.map_hover = hover
		ui.invalidate(window, "another sound is under the pointer")
	}
}

@(private="file")
glyph_draw :: proc(c: ^ui.Canvas, at: [2]f32, levels: []u8, color: ui.Color, thickness: f32) {
	step := MAP_GLYPH.x/f32(len(levels))
	for level, i in levels {
		x := at.x-MAP_GLYPH.x/2+(f32(i)+0.5)*step
		half := max(1, f32(level)/255*MAP_GLYPH.y/2)
		ui.line(c, {x, at.y-half}, {x, at.y+half}, color, thickness)
	}
}

@(private="file")
ring_draw :: proc(c: ^ui.Canvas, at: [2]f32, radius: f32, color: ui.Color, thickness: f32) {
	points: [33]ui.Canvas_Point
	for &p, i in points {
		turn := f32(i)/32*math.TAU
		p = {at.x+math.cos(turn)*radius, at.y+math.sin(turn)*radius}
	}
	ui.polyline(c, points[:], color, thickness)
}

@(private="file")
diamond_draw :: proc(c: ^ui.Canvas, at: [2]f32, radius: f32, color: ui.Color) {
	for y := -radius; y <= radius; y += 1 {
		half := radius-abs(y)
		if half > 0 { ui.line(c, {at.x-half, at.y+y}, {at.x+half, at.y+y}, color, 1.2) }
	}
}

Map_Side :: enum { Left, Right, Above }

Map_Label :: struct {
	text, key: string,
	bounds: alicorn.Rect,
}

MAP_LABEL_MAX :: 190
ATTACK_LABEL_WIDTH :: 98

// map_label places a name beside a marker. Where that side has no room it goes
// above, or below when lower is set, which keeps it off the other marker.
map_label :: proc(ctx: ^ui.UI, text, key: string, at: [2]f32, side: Map_Side, width: f32, lower := false) -> Map_Label {
	size := SIZE_META*text_scale(ctx.runtime)
	w, h := min(MAP_LABEL_MAX, text_width(ctx.runtime, text, size, 600)), size*1.3
	REACH :: 24
	x, y := at.x-w/2, at.y+REACH if lower else at.y-REACH-h
	switch side {
	case .Left: if at.x-REACH-w >= 6 { x, y = at.x-REACH-w, at.y-h/2 }
	case .Right: if at.x+REACH+w <= width-6 { x, y = at.x+REACH, at.y-h/2 }
	case .Above:
	}
	return {text, key, {clamp(x, 6, max(6, width-6-w)), max(2, y), w, h}}
}

@(private="file")
arrow_draw :: proc(c: ^ui.Canvas, tip_from: [2]f32, way: [2]f32, color: ui.Color) {
	from, to := tip_from-way*6, tip_from+way*6
	across := [2]f32{way.y, way.x}*4
	back := to-way*4
	ui.line(c, {from.x, from.y}, {to.x, to.y}, color, 1.5)
	ui.line(c, {back.x+across.x, back.y+across.y}, {to.x, to.y}, color, 1.5)
	ui.line(c, {back.x-across.x, back.y-across.y}, {to.x, to.y}, color, 1.5)
}

format_ms :: proc(ms: f64) -> string {
	if ms >= 1000 { return fmt.tprintf("%.2f s", ms/1000) }
	if ms >= 10 { return fmt.tprintf("%.0f ms", ms) }
	return fmt.tprintf("%.1f ms", ms)
}

render_sound_map :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	if ui.panel(ctx, key="sound-map-area", width=width, height=height, clip=true, fill=ui.rgb(PAPER), label="sound-map-area") {
		sound_map_contents(app, ctx, width, height)
	}
}

@(private="file")
sound_map_contents :: proc(app: ^App, ctx: ^ui.UI, width, height: f32) {
	scale := text_scale(ctx.runtime)
	size := [2]f32{width, height}
	range, ranged := map_range(app)
	labels: [3]Map_Label
	label_count := 0
	if c := ui.canvas(ctx, "sound-map", width=width, height=height); c.open {
		// From here on positions are logical units.
		ui.canvas_transform_push(&c, {0, 0}, {1/width, 1/height})
		grid := ui.rgb(0x33373B)
		for y := f32(MAP_MARGIN); y <= height-MAP_MARGIN+1; y += 32 {
			for x := f32(MAP_MARGIN); x <= width-MAP_MARGIN+1; x += 32 {
				ui.rectangle(&c, {x-0.75, y-0.75, 1.5, 1.5}, grid)
			}
		}
		if ranged {
			wave := ui.rgb(WAVE)
			// Closest first: a sound gets its shape where nothing closer has.
			taken := make([dynamic][2]f32, 0, 64, context.temp_allocator)
			chosen, hovered := -1, -1
			for p, i in app.sound_map.points {
				at := map_position(range, p.attack_ms, p.tail_ms, size)
				if i64(p.index) == app.state.selected_index && map_current(app) { chosen = i; continue }
				if p.index == app.map_hover { hovered = i }
				free := len(p.levels) > 0
				for other in taken {
					if abs(other.x-at.x) < MAP_GLYPH.x+4 && abs(other.y-at.y) < MAP_GLYPH.y+2 { free = false; break }
				}
				wave.a = 1-0.55*f32(i)/f32(max(1, len(app.sound_map.points)-1))
				if free {
					append(&taken, at)
					glyph_draw(&c, at, p.levels, wave, 2)
				} else {
					ui.circle(&c, {at.x, at.y}, MAP_DOT, wave)
				}
			}
			if hovered >= 0 {
				p := app.sound_map.points[hovered]
				at := map_position(range, p.attack_ms, p.tail_ms, size)
				ring_draw(&c, at, 18, ui.rgb(INK_2), 1.5)
				labels[label_count] = map_label(ctx, p.name, "map-label-hover", at, .Above, width)
				label_count += 1
			}
			// A and B are named on their outer sides, so that the names stay apart
			// however close the sounds are.
			side := Map_Side.Left
			a_lower := false
			if shape := app.state.similar.reference_shape; len(shape.levels) > 0 {
				at := map_position(range, shape.attack_ms, shape.tail_ms, size)
				if chosen >= 0 {
					p := app.sound_map.points[chosen]
					b := map_position(range, p.attack_ms, p.tail_ms, size)
					if b.x < at.x { side = .Right }
					a_lower = at.y > b.y
				}
				diamond_draw(&c, at, 8, ui.rgb(REF))
				labels[label_count] = map_label(ctx, fmt.tprintf("%s (A)", path_basename(app.state.similar.reference)), "map-label-a", at, side, width, a_lower)
				label_count += 1
			}
			if chosen >= 0 {
				p := app.sound_map.points[chosen]
				at := map_position(range, p.attack_ms, p.tail_ms, size)
				ui.circle(&c, {at.x, at.y}, 18, ui.rgb(PAPER))
				glyph_draw(&c, at, p.levels, ui.rgb(WAVE), 2)
				ring_draw(&c, at, 18, ui.rgb(CAND), 2.5)
				labels[label_count] = map_label(ctx, fmt.tprintf("%s (B)", p.name), "map-label-b", at, .Left if side == .Right else .Right, width, !a_lower)
				label_count += 1
			}
		}
		for label in labels[:label_count] {
			b := label.bounds
			ui.rectangle(&c, {b.x-4, b.y-1, b.w+8, b.h+2}, {0.047, 0.051, 0.055, 0.82})
		}
		if ranged {
			arrow_draw(&c, {width/2+ATTACK_LABEL_WIDTH*scale/2+8, height-15*scale}, {1, 0}, ui.rgb(INK))
			arrow_draw(&c, {15, 16*scale}, {0, -1}, ui.rgb(INK))
		}
		ui.canvas_transform_pop(&c)
	}
	for label in labels[:label_count] {
		_ = ui.positioned_text(ctx, label.text, label.bounds.x, label.bounds.y, key=label.key, size=SIZE_META, color=ui.rgb(INK),
			max_width=label.bounds.w+2, text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=600})
	}
	message := ""
	if !ranged { message = "Measuring how these sounds start and fade…" if app.state.total > 0 else "No similar sounds here" }
	if len(message) > 0 {
		_ = ui.positioned_text(ctx, message, width/2, height/2, key="map-message", size=SIZE_CONTROL,
			color=ui.rgb(INK_2), horizontal=.Center)
		return
	}
	axis :: proc(ctx: ^ui.UI, text, key: string, x, y: f32, horizontal: alicorn.Positioned_Horizontal, strong := false) {
		_ = ui.positioned_text(ctx, text, x, y, key=key, size=SIZE_META, color=ui.rgb(INK if strong else INK_2), horizontal=horizontal)
	}
	base := height-8-14*scale
	axis(ctx, "Attack sharpness", "map-axis-attack", width/2, base, .Center, true)
	axis(ctx, format_ms(range.attack[1]), "map-attack-slow", MAP_MARGIN, base, .Start)
	axis(ctx, format_ms(range.attack[0]), "map-attack-fast", width-MAP_MARGIN, base, .End)
	axis(ctx, fmt.tprintf("Tail length  %s", format_ms(range.tail[1])), "map-axis-tail", 26, 8, .Start, true)
	axis(ctx, format_ms(range.tail[0]), "map-tail-short", 10, base-16*scale, .Start)
}
