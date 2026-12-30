package main

import "core:fmt"
import "core:math"
import "core:slice"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The map places every match by two measurements of the sound itself: how fast
// it starts and how long it fades. Position is never adjusted to look better, so
// sounds that measure alike lie on top of each other; the closest match is drawn
// and the others shrink to dots. The axes fit most of the matches. The few that
// measure far from the rest stand at the edge, marked as lying further out.
//
// It is one drawing and takes the pointer by position. The ranked list beside it
// is its keyboard and screen reader equal: both choose the same match.

MAP_MARGIN :: 40
MAP_REACH :: 24 // how near a click must be to choose a sound
MAP_GLYPH :: [2]f32{26, 20}
MAP_DOT :: 2.5
MAP_RING :: 18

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

// Sets of at least this many leave their extremes out of the axes.
MAP_FEW :: 20
MAP_LEFT_OUT :: 0.05

map_range :: proc(app: ^App) -> (r: Map_Range, ok: bool) {
	points := app.sound_map.points
	shape := app.state.similar.reference_shape
	if len(points) == 0 && len(shape.levels) == 0 { return }
	attacks := make([dynamic]f64, 0, len(points), context.temp_allocator)
	tails := make([dynamic]f64, 0, len(points), context.temp_allocator)
	for p in points {
		append(&attacks, max(p.attack_ms, ATTACK_FLOOR))
		append(&tails, max(p.tail_ms, TAIL_FLOOR))
	}
	covering :: proc(values: []f64, reference: f64) -> (range: [2]f64) {
		range = {reference, reference}
		if len(values) > 0 {
			slice.sort(values)
			skip := int(f64(len(values))*MAP_LEFT_OUT) if len(values) >= MAP_FEW else 0
			range = {values[skip], values[len(values)-1-skip]}
			if reference > 0 { range = {min(range[0], reference), max(range[1], reference)} }
		}
		// Never less than two octaves, so that a set of near-equal sounds looks it.
		if range[1]/range[0] >= 4 { return }
		middle := math.sqrt(range[0]*range[1])
		return {middle/2, middle*2}
	}
	measured := len(shape.levels) > 0
	r.attack = covering(attacks[:], max(shape.attack_ms, ATTACK_FLOOR) if measured else 0)
	r.tail = covering(tails[:], max(shape.tail_ms, TAIL_FLOOR) if measured else 0)
	return r, true
}

// Map_View is where the person has moved the map to. Zero is all of the axes.
Map_View :: struct {
	zoom: f32,
	center: [2]f32, // from the middle, in widths and heights of the fitted map
	pressed, panning: bool,
	press, press_center: [2]f32,
}

MAP_ZOOM_MOST :: 24
MAP_ZOOM_LEAST :: 0.4

map_zoom :: proc(view: Map_View) -> f32 { return 1 if view.zoom <= 0 else view.zoom }

map_fitted :: proc(view: Map_View) -> bool { return map_zoom(view) == 1 && view.center == {} }

// map_zoom_to keeps what is at a place of the map there.
map_zoom_to :: proc(view: ^Map_View, wanted: f32, at := [2]f32{0.5, 0.5}) {
	old, next := map_zoom(view^), clamp(wanted, MAP_ZOOM_LEAST, MAP_ZOOM_MOST)
	view.center += (at-0.5)*(1/old-1/next)
	view.zoom = next
	map_center_limit(view)
}

map_center_limit :: proc(view: ^Map_View) {
	for &c in view.center { c = clamp(c, -1, 1) }
}

map_inner :: proc(size: [2]f32) -> [2]f32 { return {max(1, size.x-2*MAP_MARGIN), max(1, size.y-2*MAP_MARGIN)} }

Map_Place :: struct {
	at: [2]f32,
	shown: bool,
	// Further out than the fitted axes go: which way.
	beyond: [2]f32,
}

// map_place is where a sound is on the map as it is moved now.
map_place :: proc(view: Map_View, r: Map_Range, attack_ms, tail_ms: f64, size: [2]f32) -> (place: Map_Place) {
	inner := map_inner(size)
	unit := (map_position(r, attack_ms, tail_ms, size)-MAP_MARGIN)/inner
	place.shown = true
	if map_fitted(view) {
		for value, axis in unit {
			if value < -0.001 { place.beyond[axis] = -1 }
			if value > 1.001 { place.beyond[axis] = 1 }
			unit[axis] = clamp(value, 0, 1)
		}
	} else {
		unit = (unit-0.5-view.center)*map_zoom(view)+0.5
		reach := MAP_MARGIN/inner
		place.shown = unit.x > -reach.x && unit.x < 1+reach.x && unit.y > -reach.y && unit.y < 1+reach.y
	}
	place.at = MAP_MARGIN+unit*inner
	return
}

// map_value is what an axis says at a place along it, 0 to 1 in map_position's
// direction.
map_value :: proc(view: Map_View, range: [2]f64, along: f32, axis: int) -> f64 {
	unit := (along-0.5)/map_zoom(view)+0.5+view.center[axis]
	return range[0]*math.pow(range[1]/range[0], f64(1-unit))
}

// map_position is where a sound lies on a map of that size: sharper to the
// right, longer higher up, both by ratio.
map_position :: proc(r: Map_Range, attack_ms, tail_ms: f64, size: [2]f32) -> [2]f32 {
	along :: proc(value, floor: f64, range: [2]f64) -> f32 {
		return f32(math.ln(max(value, floor)/range[0])/math.ln(range[1]/range[0]))
	}
	x := 1-along(attack_ms, ATTACK_FLOOR, r.attack)
	y := 1-along(tail_ms, TAIL_FLOOR, r.tail)
	return MAP_MARGIN+[2]f32{x, y}*map_inner(size)
}

// map_pick is the sound nearest to a place on the map. Of sounds in one place it
// is the closest match, which is the one drawn.
map_pick :: proc(app: ^App, at, size: [2]f32) -> (point: Map_Point, ok: bool) {
	r := map_range(app) or_return
	best := f32(MAP_REACH*MAP_REACH)
	for p in app.sound_map.points {
		place := map_place(app.map_view, r, p.attack_ms, p.tail_ms, size)
		if !place.shown { continue }
		d := place.at-at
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

// map_pointer shows the sound under the pointer, whether on the map or in the
// list, chooses it when pressed on the map, and moves the map by dragging.
map_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	view := &app.map_view
	rt := ui.runtime_of(window)
	primary := event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY
	if event.kind == .Up || event.kind == .Cancel { view.pressed, view.panning = false, false }
	hover := -1
	if app.state.similar.listed && map_current(app) {
		info, found := alicorn.node_info(rt, map_node(rt))
		b := info.bounds
		if row, listed := row_entry(app, rt, target); listed && target != 0 { hover = row.index }
		if found && view.pressed && event.kind == .Move {
			moved := [2]f32{event.x, event.y}-view.press
			if abs(moved.x) > 4 || abs(moved.y) > 4 { view.panning = true }
			if view.panning {
				view.center = view.press_center-moved/map_inner({b.w, b.h})/map_zoom(view^)
				map_center_limit(view)
				ui.invalidate(window, "the map was moved")
			}
		} else if found && target == 0 && event.x >= b.x && event.x < b.x+b.w && event.y >= b.y && event.y < b.y+b.h {
			point, near := map_pick(app, {event.x-b.x, event.y-b.y}, {b.w, b.h})
			if near { hover = point.index }
			if event.kind == .Down && primary {
				view.pressed, view.press, view.press_center = true, {event.x, event.y}, view.center
				if !near && event.click_count == 2 {
					view^ = {}
					ui.invalidate(window, "the map was fitted")
				}
				if near {
					send(app, Command{op="select", id=point.id, index=point.index,
						listing_revision=app.sound_map.listing_revision, audition=settings_now(app).preview_on_click})
					app.keyboard_selection = true // bring its row into view
				}
			}
		}
	}
	if hover != app.map_hover {
		app.map_hover = hover
		ui.invalidate(window, "another sound is under the pointer")
	}
}

// map_scroll zooms about the pointer: a wheel turned away from the person goes in.
map_scroll :: proc(app: ^App, window: ui.Application_Context, event: ui.Scroll_Event) -> bool {
	if !app.state.similar.listed { return false }
	rt := ui.runtime_of(window)
	info, found := alicorn.node_info(rt, map_node(rt))
	b := info.bounds
	if !found || event.x < b.x || event.x >= b.x+b.w || event.y < b.y || event.y >= b.y+b.h { return false }
	if app.settings_open && event.x >= app.settings_left { return false }
	delta := event.delta_y
	if abs(delta) < 0.001 { delta = f32(event.ticks_y) }
	if abs(delta) < 0.001 { return true }
	factor := 1+min(abs(delta)*0.18, 0.6)
	at := ([2]f32{event.x-b.x, event.y-b.y}-MAP_MARGIN)/map_inner({b.w, b.h})
	map_zoom_to(&app.map_view, map_zoom(app.map_view)*(factor if delta > 0 else 1/factor), at)
	ui.invalidate(window, "the map was zoomed")
	return true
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

Map_Side :: enum { Left, Right, Above }

Map_Label :: struct {
	text, key: string,
	bounds: alicorn.Rect,
}

MAP_LABEL_MAX :: 190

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

// beyond_draw points from a sound at the edge to where it would really be.
@(private="file")
beyond_draw :: proc(c: ^ui.Canvas, at, way: [2]f32, color: ui.Color) {
	from, to := at+way*5, at+way*11
	across := [2]f32{way.y, -way.x}*3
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
			view := app.map_view
			wave := ui.rgb(WAVE)
			// Closest first: a sound gets its shape where nothing closer has.
			taken := make([dynamic][2]f32, 0, 64, context.temp_allocator)
			chosen, hovered := -1, -1
			for p, i in app.sound_map.points {
				place := map_place(view, range, p.attack_ms, p.tail_ms, size)
				at := place.at
				if i64(p.index) == app.state.selected_index && map_current(app) { chosen = i; continue }
				if p.index == app.map_hover { hovered = i }
				if !place.shown { continue }
				wave.a = 1-0.55*f32(i)/f32(max(1, len(app.sound_map.points)-1))
				if place.beyond != {} {
					ui.circle(&c, {at.x, at.y}, MAP_DOT, wave)
					beyond_draw(&c, at, place.beyond, wave)
					continue
				}
				free := len(p.levels) > 0
				for other in taken {
					if abs(other.x-at.x) < MAP_GLYPH.x+4 && abs(other.y-at.y) < MAP_GLYPH.y+2 { free = false; break }
				}
				if free {
					append(&taken, at)
					glyph_draw(&c, at, p.levels, wave, 2)
				} else {
					ui.circle(&c, {at.x, at.y}, MAP_DOT, wave)
				}
			}
			if hovered >= 0 {
				p := app.sound_map.points[hovered]
				if place := map_place(view, range, p.attack_ms, p.tail_ms, size); place.shown {
					ring_draw(&c, place.at, MAP_RING, ui.rgb(HOVER), 1.5)
					labels[label_count] = map_label(ctx, p.name, "map-label-hover", place.at, .Above, width)
					label_count += 1
				}
			}
			a, b: Map_Place
			shape := app.state.similar.reference_shape
			measured := len(shape.levels) > 0
			if measured { a = map_place(view, range, shape.attack_ms, shape.tail_ms, size) }
			if chosen >= 0 {
				p := app.sound_map.points[chosen]
				b = map_place(view, range, p.attack_ms, p.tail_ms, size)
			}
			// A and B are named on their outer sides, so that the names stay apart
			// however close the sounds are.
			side := Map_Side.Left
			a_lower := false
			if a.shown && b.shown {
				if b.at.x < a.at.x { side = .Right }
				a_lower = a.at.y > b.at.y
				way := b.at-a.at
				if far := math.sqrt(way.x*way.x+way.y*way.y); far > 2*MAP_RING+4 {
					step := way*(MAP_RING/far)
					from, to := a.at+step, b.at-step
					ink := ui.rgb(INK)
					ui.line(&c, {from.x, from.y}, {to.x, to.y}, {ink.r, ink.g, ink.b, 0.35}, 1)
				}
			}
			status := app.state.playback.status
			heard := app.state.playback.file if status == "playing" || status == "paused" else ""
			marker :: proc(c: ^ui.Canvas, place: Map_Place, levels: []u8, color: ui.Color, playing: bool) {
				ui.circle(c, {place.at.x, place.at.y}, MAP_RING, ui.rgb(PAPER))
				glyph_draw(c, place.at, levels, ui.rgb(WAVE), 2)
				ring_draw(c, place.at, MAP_RING, color, 2.5)
				if place.beyond != {} { beyond_draw(c, place.at+place.beyond*MAP_RING, place.beyond, color) }
				if playing { ring_draw(c, place.at, MAP_RING+5, ui.rgb(PLAY), 1.5) }
			}
			if a.shown {
				reference := app.state.similar.reference
				marker(&c, a, shape.levels, ui.rgb(FOCUS), len(heard) > 0 && heard == reference)
				labels[label_count] = map_label(ctx, fmt.tprintf("A  %s", path_basename(reference)), "map-label-a", a.at, side, width, a_lower)
				label_count += 1
			}
			if b.shown {
				p := app.sound_map.points[chosen]
				marker(&c, b, p.levels, ui.rgb(CAND), len(heard) > 0 && heard == app.state.selected.path)
				labels[label_count] = map_label(ctx, fmt.tprintf("B  %s", p.name), "map-label-b", b.at, .Left if side == .Right else .Right, width, !a_lower)
				label_count += 1
			}
		}
		for label in labels[:label_count] {
			b := label.bounds
			ui.rectangle(&c, {b.x-4, b.y-1, b.w+8, b.h+2}, {0.047, 0.051, 0.055, 0.82})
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
	axis :: proc(ctx: ^ui.UI, text, key: string, x, y: f32, horizontal: alicorn.Positioned_Horizontal) {
		_ = ui.positioned_text(ctx, text, x, y, key=key, size=SIZE_META, color=ui.rgb(INK_2), horizontal=horizontal)
	}
	view := app.map_view
	base := height-8-14*scale
	axis(ctx, fmt.tprintf("Softer attack  %s", format_ms(map_value(view, range.attack, 0, 0))), "map-attack-slow", MAP_MARGIN, base, .Start)
	axis(ctx, fmt.tprintf("%s  Sharper attack", format_ms(map_value(view, range.attack, 1, 0))), "map-attack-fast", width-10, base, .End)
	axis(ctx, fmt.tprintf("Longer tail  %s", format_ms(map_value(view, range.tail, 0, 1))), "map-tail-long", 10, 8, .Start)
	axis(ctx, fmt.tprintf("Shorter tail  %s", format_ms(map_value(view, range.tail, 1, 1))), "map-tail-short", 10, base-18*scale, .Start)
	map_zoom_keys(app, ctx, width, scale)
}

@(private="file")
map_zoom_keys :: proc(app: ^App, ctx: ^ui.UI, width, scale: f32) {
	view := &app.map_view
	zoom := map_zoom(view^)
	key_height := GROUP_KEY_HEIGHT*scale
	group: alicorn.Node_ID
	if ui.panel(ctx, key="map-zoom-group", width=WAVEFORM_ZOOM_WIDTH, height=key_height+2*GROUP_PADDING,
		padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=ui.rgb(BODY)) {
		group = ui.current_container(ctx)
		if ui.row(ctx, key="map-zoom-keys", height=key_height, align=.Center, clip=true) {
			if key_button(app, ctx, "Zoom the map out", "map-zoom-out", ZOOM_KEY_WIDTH, key_height, {label="−", quiet=true, disabled=zoom <= MAP_ZOOM_LEAST, tip="Zoom out (wheel down, or −)"}) { map_zoom_to(view, zoom/1.4) }
			if key_button(app, ctx, "Fit the map", "map-zoom-fit", ZOOM_KEY_WIDTH, key_height, {label="Fit", quiet=true, disabled=map_fitted(view^), tip="Show all the matches again (0, or double-click)"}) { view^ = {} }
			if key_button(app, ctx, "Zoom the map in", "map-zoom-in", ZOOM_KEY_WIDTH, key_height, {label="+", quiet=true, disabled=zoom >= MAP_ZOOM_MOST, tip="Zoom in (wheel up, or +); drag to move"}) { map_zoom_to(view, zoom*1.4) }
		}
	}
	_ = alicorn.position_child(ctx, group, alicorn.positioned(width-WAVEFORM_ZOOM_WIDTH-8, 8))
}
