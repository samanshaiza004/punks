package main

import "core:fmt"
import "core:math"
import "core:slice"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The map places every match by two measurements of the sound itself: at first how
// fast it starts and how long it fades. Position is never adjusted to look better, so
// sounds that measure alike lie on top of each other; the closest match is drawn
// and the others shrink to dots. The axes fit most of the matches. The few that
// measure far from the rest stand at the edge, marked as lying further out.
//
// It is one drawing and takes the pointer by position. The ranked list beside it
// is its keyboard and screen reader equal: both choose the same match.

MAP_MARGIN :: 40

// map_from and map_to are the margins around the places. Above and below is room
// for what the axes say, and for the keys, so that no sound is under those; a low
// map needs the height more.
map_from :: proc(size: [2]f32) -> [2]f32 { return {MAP_MARGIN, 70 if size.y >= MAP_TALL else MAP_MARGIN} }
map_to :: proc(size: [2]f32) -> [2]f32 { return {MAP_MARGIN, 52 if size.y >= MAP_TALL else MAP_MARGIN} }
MAP_TALL :: 280
MAP_REACH :: 24 // how near a click must be to choose a sound
MAP_GLYPH :: [2]f32{26, 20}
MAP_DOT :: 2.5
MAP_RING :: 18

// Map_Shape is what was measured of a sound. The definitions, and the tests that
// they hold for, are in punks-core/src/shape.rs.
Map_Shape :: struct {
	attack_ms, tail_ms, active_ms, brightness_hz, low: f64,
	levels: []u8,
}

Map_Point :: struct {
	index: int,
	id, name: string,
	attack_ms, tail_ms, active_ms, brightness_hz, low: f64,
	levels: []u8,
}

map_shape_of :: proc(p: Map_Point) -> Map_Shape {
	return {p.attack_ms, p.tail_ms, p.active_ms, p.brightness_hz, p.low, p.levels}
}

// Map_Axis is a measurement that an axis can stand for.
Map_Axis :: enum { Attack, Tail, Active, Brightness, Low }

// less and more name the ends. Values below the floor are placed at it, since the
// axes go by ratio.
Map_Axis_Words :: struct { name, less, more, tip: string, floor: f64 }

map_axis_words := [Map_Axis]Map_Axis_Words{
	.Attack = {"Attack", "Sharper attack", "Softer attack", "how fast it starts: from 10% to 90% of its loudest", 0.25},
	.Tail = {"Tail", "Shorter tail", "Longer tail", "how long it takes to fall by 20 dB", 5},
	.Active = {"Active duration", "Shorter", "Longer", "how long it sounds, without the silence around it", 5},
	.Brightness = {"Brightness", "Darker", "Brighter", "the middle of its power across frequency", 20},
	.Low = {"Low end", "Less low end", "More low end", "the share of its power below 200 Hz", 0.001},
}

MAP_AXES :: [2]Map_Axis{.Attack, .Tail}

map_axes :: proc(app: ^App) -> [2]Map_Axis { return app.map_axes.? or_else MAP_AXES }

map_measure :: proc(shape: Map_Shape, axis: Map_Axis) -> f64 {
	value := f64(0)
	switch axis {
	case .Attack: value = shape.attack_ms
	case .Tail: value = shape.tail_ms
	case .Active: value = shape.active_ms
	case .Brightness: value = shape.brightness_hz
	case .Low: value = shape.low
	}
	return max(value, map_axis_words[axis].floor)
}

map_measure_text :: proc(value: f64, axis: Map_Axis) -> string {
	#partial switch axis {
	case .Brightness: return fmt.tprintf("%.1f kHz", value/1000) if value >= 1000 else fmt.tprintf("%.0f Hz", value)
	case .Low: return fmt.tprintf("%.1f%%" if value < 0.1 else "%.0f%%", 100*min(value, 1))
	}
	return format_ms(value)
}

// map_more_first is whether the larger values are at the left or top. Up is
// always more. To the right is more too, but a sharper attack for a shorter one.
map_more_first :: proc(axis: Map_Axis, direction: int) -> bool { return direction == 1 || axis == .Attack }

Sound_Map :: struct {
	v: u32,
	listing_revision: u64,
	points: []Map_Point,
}

// Map_Range is what the axes stand for and cover: x, then y.
Map_Range :: struct {
	axes: [2]Map_Axis,
	of: [2][2]f64,
}

// Sets of at least this many leave their extremes out of the axes.
MAP_FEW :: 20
MAP_LEFT_OUT :: 0.05

map_range :: proc(app: ^App) -> (r: Map_Range, ok: bool) {
	points := app.sound_map.points
	shape := app.state.similar.reference_shape
	measured := len(shape.levels) > 0
	if len(points) == 0 && !measured { return }
	r.axes = map_axes(app)
	values := make([]f64, len(points), context.temp_allocator)
	for axis, direction in r.axes {
		for p, i in points { values[i] = map_measure(map_shape_of(p), axis) }
		slice.sort(values)
		range: [2]f64
		if len(values) > 0 {
			skip := int(f64(len(values))*MAP_LEFT_OUT) if len(values) >= MAP_FEW else 0
			range = {values[skip], values[len(values)-1-skip]}
		}
		if measured {
			reference := map_measure(shape, axis)
			range = {min(range[0], reference), max(range[1], reference)} if len(values) > 0 else {reference, reference}
		}
		// Never less than two octaves, so that a set of near-equal sounds looks it.
		if range[1]/range[0] < 4 {
			middle := math.sqrt(range[0]*range[1])
			range = {middle/2, middle*2}
			// There is no more than all of the power.
			if axis == .Low && range[1] > 1 { range = {0.25, 1} }
		}
		r.of[direction] = range
	}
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

map_inner :: proc(size: [2]f32) -> [2]f32 {
	inner := size-map_from(size)-map_to(size)
	return {max(1, inner.x), max(1, inner.y)}
}

Map_Place :: struct {
	at: [2]f32,
	shown: bool,
	// Further out than the fitted axes go: which way.
	beyond: [2]f32,
}

// map_place is where a sound is on the map as it is moved now.
map_place :: proc(view: Map_View, r: Map_Range, shape: Map_Shape, size: [2]f32) -> (place: Map_Place) {
	inner := map_inner(size)
	unit := (map_position(r, shape, size)-map_from(size))/inner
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
	place.at = map_from(size)+unit*inner
	return
}

// map_value is what an axis says at a place along it, 0 to 1 from the left or top.
map_value :: proc(view: Map_View, r: Map_Range, along: f32, direction: int) -> f64 {
	unit := (along-0.5)/map_zoom(view)+0.5+view.center[direction]
	if map_more_first(r.axes[direction], direction) { unit = 1-unit }
	range := r.of[direction]
	return range[0]*math.pow(range[1]/range[0], f64(unit))
}

// map_position is where a sound lies on a map of that size, by ratio.
map_position :: proc(r: Map_Range, shape: Map_Shape, size: [2]f32) -> [2]f32 {
	unit: [2]f32
	for axis, direction in r.axes {
		range := r.of[direction]
		along := f32(math.ln(map_measure(shape, axis)/range[0])/math.ln(range[1]/range[0]))
		unit[direction] = 1-along if map_more_first(axis, direction) else along
	}
	return map_from(size)+unit*map_inner(size)
}

// map_pick is the sound nearest to a place on the map. Of sounds in one place it
// is the closest match, which is the one drawn.
map_pick :: proc(app: ^App, at, size: [2]f32) -> (point: Map_Point, ok: bool) {
	r := map_range(app) or_return
	best := f32(MAP_REACH*MAP_REACH)
	for p in app.sound_map.points {
		place := map_place(app.map_view, r, map_shape_of(p), size)
		if !place.shown { continue }
		d := place.at-at
		if square := d.x*d.x+d.y*d.y; square < best { best, point, ok = square, p, true }
	}
	return
}

// Where sounds lie on top of each other, resting on them spreads them out so that
// each can be heard and chosen. It is a trial, off unless asked for in Settings.
//
// Their places stay marked, with a line to where each is shown. The same crowd is
// always spread the same way, nothing moves once it is spread, and leaving it puts
// everything back. The list has the same sounds.
Map_Spread :: struct {
	open: bool,
	// The place rested on, and the middle of where they are shown: the same but
	// near the map's edge.
	at, middle: [2]f32,
	members: [MAP_SPREAD_MOST]int, // indices in points, closest match first
	count, more: int,
	resting: [2]f32,
	due_ns: u64,
}

MAP_SPREAD_NEAR :: 14 // how close sounds must lie to count as one crowd
MAP_SPREAD_INNER :: 8
MAP_SPREAD_MOST :: 22
MAP_SPREAD_REST_NS :: u64(220_000_000)

map_spread_radius :: proc(count: int) -> f32 { return 44 if count <= MAP_SPREAD_INNER else 84 }

// map_spread_reach is how far from the middle the pointer still belongs to it.
map_spread_reach :: proc(count: int) -> f32 { return map_spread_radius(count)+22 }

map_crowd :: proc(app: ^App, at, size: [2]f32) -> (s: Map_Spread) {
	r, ranged := map_range(app)
	if !ranged { return }
	s.at = at
	for p, i in app.sound_map.points {
		place := map_place(app.map_view, r, map_shape_of(p), size)
		if d := place.at-at; !place.shown || d.x*d.x+d.y*d.y > MAP_SPREAD_NEAR*MAP_SPREAD_NEAR { continue }
		if s.count < MAP_SPREAD_MOST { s.members[s.count] = i; s.count += 1 } else { s.more += 1 }
	}
	reach := map_spread_reach(s.count)
	for &m, axis in s.middle { m = clamp(at[axis], min(reach, size[axis]/2), max(size[axis]-reach, size[axis]/2)) }
	return
}

// map_spread_spots is where each member is shown: the closest matches on the inner
// ring, and on each ring in the order they lie around the crowd.
map_spread_spots :: proc(app: ^App, s: Map_Spread, size: [2]f32) -> (spots: [MAP_SPREAD_MOST][2]f32) {
	r, _ := map_range(app)
	Turn :: struct { member: int, angle: f32 }
	for ring in 0..<2 {
		first, last := ring*MAP_SPREAD_INNER, min(s.count, MAP_SPREAD_INNER if ring == 0 else MAP_SPREAD_MOST)
		if last <= first { break }
		turns: [MAP_SPREAD_MOST]Turn
		for i in first..<last {
			d := map_place(app.map_view, r, map_shape_of(app.sound_map.points[s.members[i]]), size).at-s.at
			turns[i-first] = {i, math.atan2(d.y, d.x)}
		}
		// Stable, so that sounds in one place keep the order of the ranking.
		slice.stable_sort_by(turns[:last-first], proc(a, b: Turn) -> bool { return a.angle < b.angle })
		for turn, i in turns[:last-first] {
			angle := f32(i)/f32(last-first)*math.TAU-math.PI/2
			spots[turn.member] = s.middle+[2]f32{math.cos(angle), math.sin(angle)}*map_spread_radius(MAP_SPREAD_INNER if ring == 0 else MAP_SPREAD_MOST)
		}
	}
	return
}

// map_spread_due opens the crowd the pointer has rested on.
map_spread_due :: proc(app: ^App, window: ui.Application_Context) {
	resting := app.map_spread.resting
	app.map_spread = {}
	info, found := alicorn.node_info(ui.runtime_of(window), map_node(ui.runtime_of(window)))
	if !found || !app.state.similar.listed || !map_current(app) || app.map_view.pressed { return }
	size := [2]f32{info.bounds.w, info.bounds.h}
	point := map_pick(app, resting, size) or_else {}
	r, ranged := map_range(app)
	if len(point.id) == 0 || !ranged { return }
	crowd := map_crowd(app, map_place(app.map_view, r, map_shape_of(point), size).at, size)
	if crowd.count < 2 { return }
	crowd.open = true
	app.map_spread = crowd
	app.map_hover = -1 // that one has moved away from under the pointer
	ui.invalidate(window, "crowded sounds were spread")
}

// map_spread_point is the spread sound under the pointer. inside is whether the
// pointer still belongs to the spread at all.
@(private="file")
map_spread_point :: proc(app: ^App, at, size: [2]f32) -> (point: Map_Point, near, inside: bool) {
	s := app.map_spread
	d := at-s.middle
	if reach := map_spread_reach(s.count); d.x*d.x+d.y*d.y > reach*reach { return }
	spots := map_spread_spots(app, s, size)
	best := f32(MAP_GLYPH.x*MAP_GLYPH.x)*0.45
	for spot, i in spots[:s.count] {
		away := spot-at
		if square := away.x*away.x+away.y*away.y; square < best { best, point, near = square, app.sound_map.points[s.members[i]], true }
	}
	return point, near, true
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
			at, size := [2]f32{event.x-b.x, event.y-b.y}, [2]f32{b.w, b.h}
			point, near := map_pick(app, at, size)
			if app.map_spread.open {
				if spread, over, inside := map_spread_point(app, at, size); inside { point, near = spread, over } else {
					app.map_spread = {}
					ui.invalidate(window, "the crowd was left")
				}
			}
			if s := &app.map_spread; !s.open && settings_now(app).spread_map {
				if moved := at-s.resting; !near { s.due_ns = 0 } else if s.due_ns == 0 || abs(moved.x) > 2 || abs(moved.y) > 2 {
					s.resting = at
					s.due_ns = alicorn.runtime_monotonic_now_ns(rt)+MAP_SPREAD_REST_NS
				}
				frequent_schedule(app, window)
			}
			if near { hover = point.index }
			if event.kind == .Down && primary {
				view.pressed, view.press, view.press_center = true, {event.x, event.y}, view.center
				if !near && event.click_count == 2 {
					view^ = {}
					ui.invalidate(window, "the map was fitted")
				}
				if app.map_spread.open { view.pressed = false } // nothing may move in it
				if near {
					send(app, Command{op="select", id=point.id, index=point.index,
						listing_revision=app.sound_map.listing_revision, audition=settings_now(app).preview_on_click})
					app.keyboard_selection = true // bring its row into view
				}
			}
		} else if app.map_spread.open || app.map_spread.due_ns != 0 {
			app.map_spread = {}
			frequent_schedule(app, window)
			ui.invalidate(window, "the crowd was left")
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
	at := ([2]f32{event.x-b.x, event.y-b.y}-map_from({b.w, b.h}))/map_inner({b.w, b.h})
	map_zoom_to(&app.map_view, map_zoom(app.map_view)*(factor if delta > 0 else 1/factor), at)
	app.map_spread = {}
	ui.invalidate(window, "the map was zoomed")
	return true
}

// glyph_draw is the shape of a sound as a few bars about its point.
@(private="file")
glyph_draw :: proc(c: ^ui.Canvas, at: [2]f32, levels: []u8, color: ui.Color) {
	peaks := make([][2]i16, len(levels), context.temp_allocator)
	// The quietest is a dot, so that the shape keeps its width.
	for level, i in levels { reach := max(i16(level)*128, 32767/10); peaks[i] = {-reach, reach} }
	ui.canvas_transform_push(c, {at.x-MAP_GLYPH.x/2, at.y-MAP_GLYPH.y/2}, {MAP_GLYPH.x, MAP_GLYPH.y})
	ui.canvas_waveform(c, peaks, 0, 1, color, 2, .Bars)
	ui.canvas_transform_pop(c)
}

// MAP_SAME is how near A and B must be to be drawn as one marker with two rings.
MAP_SAME :: 4

// leader_draw joins a marker to a name that found no room next to it.
@(private="file")
leader_draw :: proc(c: ^ui.Canvas, at: [2]f32, ring: f32, label: alicorn.Rect, color: ui.Color) {
	end := [2]f32{clamp(at.x, label.x, label.x+label.w), clamp(at.y, label.y, label.y+label.h)}
	way := end-at
	far := math.sqrt(way.x*way.x+way.y*way.y)
	if far < ring+8 { return }
	from := at+way*(ring/far)
	ink := color
	ink.a = 0.6
	ui.line(c, {from.x, from.y}, {end.x, end.y}, ink, 1)
}

// spread_draw shows a crowd spread out over the map, and says which of it is under
// the pointer.
@(private="file")
spread_draw :: proc(app: ^App, c: ^ui.Canvas, range: Map_Range, size: [2]f32) -> (at: [2]f32, name: string, over: bool) {
	s := app.map_spread
	paper, line := ui.rgb(BODY), ui.rgb(INK_2)
	reach := map_spread_reach(s.count)
	paper.a = 0.96
	line.a = 0.35
	ui.circle(c, {s.middle.x, s.middle.y}, reach, paper)
	ui.ring(c, {s.middle.x, s.middle.y}, reach, line, 1)
	spots := map_spread_spots(app, s, size)
	for spot, i in spots[:s.count] {
		p := app.sound_map.points[s.members[i]]
		true_place := map_place(app.map_view, range, map_shape_of(p), size).at
		ui.line(c, {true_place.x, true_place.y}, {spot.x, spot.y}, line, 1)
	}
	if shape := app.state.similar.reference_shape; len(shape.levels) > 0 {
		a := map_place(app.map_view, range, shape, size)
		if d := a.at-s.middle; a.shown && d.x*d.x+d.y*d.y < reach*reach { ui.ring(c, {a.at.x, a.at.y}, MAP_DOT+3, ui.rgb(FOCUS), 2) }
	}
	for spot, i in spots[:s.count] {
		p := app.sound_map.points[s.members[i]]
		true_place := map_place(app.map_view, range, map_shape_of(p), size).at
		ui.circle(c, {true_place.x, true_place.y}, MAP_DOT, ui.rgb(WAVE))
		ui.circle(c, {spot.x, spot.y}, MAP_RING-2, ui.rgb(PAPER))
		glyph_draw(c, spot, p.levels, ui.rgb(WAVE))
		if i64(p.index) == app.state.selected_index { ui.ring(c, {spot.x, spot.y}, MAP_RING-2, ui.rgb(CAND), 2) }
		if p.index == app.map_hover {
			ui.ring(c, {spot.x, spot.y}, MAP_RING-2, ui.rgb(HOVER), 1.5)
			at, name, over = spot, p.name, true
		}
	}
	return
}

Map_Side :: enum { Left, Right, Above }

Map_Label :: struct {
	text, key: string,
	bounds: alicorn.Rect,
}

MAP_LABEL_MAX :: 190

// map_label places a name beside a marker. Where that side has no room it goes
// above, or below when lower is set, which keeps it off the other marker.
map_label :: proc(ctx: ^ui.UI, text, key: string, at: [2]f32, side: Map_Side, width: f32, lower := false, reach := f32(24)) -> Map_Label {
	size := SIZE_META*text_scale(ctx.runtime)
	w, h := min(MAP_LABEL_MAX, text_width(ctx.runtime, text, size, 600)), size*1.3
	x, y := at.x-w/2, at.y+reach if lower else at.y-reach-h
	switch side {
	case .Left: if at.x-reach-w >= 6 { x, y = at.x-reach-w, at.y-h/2 }
	case .Right: if at.x+reach+w <= width-6 { x, y = at.x+reach, at.y-h/2 }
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
	ui.polyline(c, {{back.x+across.x, back.y+across.y}, {to.x, to.y}, {back.x-across.x, back.y-across.y}}, color, 1.5)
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
	chosen, hovered := -1, -1
	if c := ui.canvas(ctx, "sound-map", width=width, height=height); c.open {
		_ = alicorn.semantic_description(ctx, .Group, "Map of similar sounds", description="The list has the same sounds, closest first")
		// From here on positions are logical units.
		ui.canvas_transform_push(&c, {0, 0}, {1/width, 1/height})
		grid := ui.rgb(0x33373B)
		for y := map_from(size).y; y <= height-map_to(size).y+1; y += 32 {
			for x := f32(MAP_MARGIN); x <= width-MAP_MARGIN+1; x += 32 {
				ui.circle(&c, {x, y}, 0.85, grid)
			}
		}
		if ranged {
			view := app.map_view
			wave := ui.rgb(WAVE)
			// Closest first: a sound gets its shape where nothing closer has.
			taken := make([dynamic][2]f32, 0, 64, context.temp_allocator)
			for p, i in app.sound_map.points {
				place := map_place(view, range, map_shape_of(p), size)
				at := place.at
				if i64(p.index) == app.state.selected_index && map_current(app) { chosen = i } // and its marker is drawn over it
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
					glyph_draw(&c, at, p.levels, wave)
				} else {
					ui.circle(&c, {at.x, at.y}, MAP_DOT, wave)
				}
			}
		}
		ui.canvas_transform_pop(&c)
	}
	// What the pointer and the selection change is drawn over the sounds, on its own,
	// so that the sounds stay as they are.
	if c := ui.canvas(ctx, "sound-map-marks", width=width, height=height); c.open {
		_ = alicorn.position_child(ctx, c.node, alicorn.positioned(0, 0))
		ui.canvas_transform_push(&c, {0, 0}, {1/width, 1/height})
		if ranged {
			view := app.map_view
			if hovered >= 0 && hovered != chosen && !app.map_spread.open {
				p := app.sound_map.points[hovered]
				if place := map_place(view, range, map_shape_of(p), size); place.shown {
					ui.ring(&c, {place.at.x, place.at.y}, MAP_RING, ui.rgb(HOVER), 1.5)
					labels[label_count] = map_label(ctx, p.name, "map-label-hover", place.at, .Above, width)
					label_count += 1
				}
			}
			a, b: Map_Place
			shape := app.state.similar.reference_shape
			measured := len(shape.levels) > 0
			if measured { a = map_place(view, range, shape, size) }
			if chosen >= 0 {
				p := app.sound_map.points[chosen]
				b = map_place(view, range, map_shape_of(p), size)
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
					// White at A and orange at B, like their rings.
					from_a, to_b := ui.rgb(FOCUS), ui.rgb(CAND)
					from_a.a = 0.55
					ui.canvas_gradient_push(&c, {from.x, from.y}, {to.x, to.y}, {from_a, to_b})
					ui.line(&c, {from.x, from.y}, {to.x, to.y}, ui.rgb(FOCUS), 1.5)
					ui.canvas_gradient_pop(&c)
				}
			}
			status := app.state.playback.status
			heard := app.state.playback.file if status == "playing" || status == "paused" else ""
			// Two that overlap are drawn as one: both rings whole, the name of each on
			// its own side. Neither is moved.
			apart := b.at-a.at
			distance := math.sqrt(apart.x*apart.x+apart.y*apart.y)
			together := a.shown && b.shown && distance < 2*MAP_RING
			same := together && distance < MAP_SAME
			b_ring := f32(MAP_RING+5 if same else MAP_RING)
			disc :: proc(c: ^ui.Canvas, place: Map_Place, ring: f32) {
				ui.circle(c, {place.at.x, place.at.y}, ring, ui.rgb(PAPER))
			}
			rings :: proc(c: ^ui.Canvas, place: Map_Place, ring: f32, color: ui.Color, playing: bool, playing_ring: f32) {
				ui.ring(c, {place.at.x, place.at.y}, ring, color, 2.5)
				if place.beyond != {} { beyond_draw(c, place.at+place.beyond*ring, place.beyond, color) }
				if playing { ui.ring(c, {place.at.x, place.at.y}, playing_ring, ui.rgb(PLAY), 1.5) }
			}
			outer := f32(MAP_RING+10 if same else MAP_RING+5)
			if a.shown {
				ui.glow(&c, {a.at.x, a.at.y}, 3.2*MAP_RING, {1, 1, 1, 0.10})
				disc(&c, a, MAP_RING)
			}
			if b.shown { disc(&c, b, b_ring) }
			if a.shown && !same {
				ink := ui.rgb(WAVE)
				if together { ink.a = 0.4 }
				glyph_draw(&c, a.at, shape.levels, ink)
			}
			if b.shown { glyph_draw(&c, b.at, app.sound_map.points[chosen].levels, ui.rgb(WAVE)) }
			if a.shown {
				reference := app.state.similar.reference
				rings(&c, a, MAP_RING, ui.rgb(FOCUS), len(heard) > 0 && heard == reference, outer)
				labels[label_count] = map_label(ctx, fmt.tprintf("A  %s", path_basename(reference)), "map-label-a", a.at, side, width, a_lower, outer+3)
				leader_draw(&c, a.at, outer, labels[label_count].bounds, ui.rgb(FOCUS))
				label_count += 1
			}
			if b.shown {
				rings(&c, b, b_ring, ui.rgb(CAND), len(heard) > 0 && heard == app.state.selected.path, outer)
				labels[label_count] = map_label(ctx, fmt.tprintf("B  %s", app.sound_map.points[chosen].name), "map-label-b", b.at, .Left if side == .Right else .Right, width, !a_lower, outer+3)
				leader_draw(&c, b.at, outer, labels[label_count].bounds, ui.rgb(CAND))
				label_count += 1
			}
			if app.map_spread.open {
				// Only one label: names of what is under it would show through.
				label_count = 0
				if at, name, over := spread_draw(app, &c, range, size); over {
					labels[0] = map_label(ctx, name, "map-label-hover", at, .Above, width)
					label_count = 1
				}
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
	ends :: proc(view: Map_View, r: Map_Range, direction: int) -> (first, last: string) {
		words := map_axis_words[r.axes[direction]]
		first, last = words.less, words.more
		if map_more_first(r.axes[direction], direction) { first, last = last, first }
		value :: proc(view: Map_View, r: Map_Range, along: f32, direction: int) -> string {
			return map_measure_text(map_value(view, r, along, direction), r.axes[direction])
		}
		first = fmt.tprintf("%s  %s", first, value(view, r, 0, direction))
		if direction == 0 { return first, fmt.tprintf("%s  %s", value(view, r, 1, direction), last) }
		return first, fmt.tprintf("%s  %s", last, value(view, r, 1, direction))
	}
	left, right := ends(view, range, 0)
	top, bottom := ends(view, range, 1)
	axis(ctx, left, "map-x-first", MAP_MARGIN, base, .Start)
	axis(ctx, right, "map-x-last", width-10, base, .End)
	axis(ctx, top, "map-y-first", 10, 8, .Start)
	axis(ctx, bottom, "map-y-last", 10, base-18*scale, .Start)
	map_axis_keys(app, ctx, range, top, width, base, scale)
	map_zoom_keys(app, ctx, width, scale)
}

@(rodata, private="file")
axis_keys := [2]string{"map-axis-x", "map-axis-y"}

// map_axis_keys name what each axis measures, and offer the other measurements.
@(private="file")
map_axis_keys :: proc(app: ^App, ctx: ^ui.UI, range: Map_Range, top: string, width, base, scale: f32) {
	for axis, direction in range.axes {
		words := map_axis_words[axis]
		way := "across" if direction == 0 else "up"
		key_width := text_width(ctx.runtime, words.name, SIZE_CONTROL*scale, 600)+20
		if ui.row(ctx, key=fmt.tprintf("map-axis-%d", direction), width=key_width, height=24*scale) {
			box := ui.current_container(ctx)
			if key_button(app, ctx, fmt.tprintf("Measure %s: %s", way, words.name), axis_keys[direction], key_width, 24*scale,
				{label=words.name, tip=fmt.tprintf("The map goes %s by %s. Press to measure something else.", way, words.tip)}) {
				node, _ := alicorn.node_by_key(ctx.runtime, alicorn.key_string(axis_keys[direction]), .Button)
				if info, found := alicorn.node_info(ctx.runtime, node); found {
					app.menu_axis = direction+1
					_ = ui.open_context_menu(ui.window_of(ctx), {info.bounds.x, info.bounds.y+info.bounds.h+2}, node)
				}
			}
			// The one across is in the middle of its axis, the other at the top of its own.
			at := [2]f32{(width-key_width)/2, base-6*scale} if direction == 0 else {8+text_width(ctx.runtime, top, SIZE_META*scale, 400)+10, 4}
			_ = alicorn.position_child(ctx, box, alicorn.positioned(at.x, at.y))
		}
	}
}

map_axis_menu :: proc(app: ^App, ctx: ^ui.UI) {
	menu, open := ui.context_menu_begin(ctx, "map-axis-menu")
	if !open { return }
	direction := app.menu_axis-1
	axes := map_axes(app)
	for axis in Map_Axis {
		ui.context_menu_item(ctx, alicorn.Action_ID(COMMAND_AXIS+int(axis)), map_axis_words[axis].name, enabled=axis != axes[direction])
	}
	chosen := int(ui.context_menu_end(ctx, menu))-COMMAND_AXIS
	if chosen < 0 || chosen >= len(Map_Axis) { return }
	map_axis_choose(app, direction, Map_Axis(chosen))
}

// map_axis_choose gives an axis another measurement. The other axis takes the old
// one if it had the new, so that they always differ.
map_axis_choose :: proc(app: ^App, direction: int, axis: Map_Axis) {
	axes := map_axes(app)
	if axes[1-direction] == axis { axes[1-direction] = axes[direction] }
	axes[direction] = axis
	app.map_axes = axes
	app.map_view, app.map_spread = {}, {}
}

@(private="file")
map_zoom_keys :: proc(app: ^App, ctx: ^ui.UI, width, scale: f32) {
	view := &app.map_view
	zoom := map_zoom(view^)
	key_height := GROUP_KEY_HEIGHT*scale
	keys := [?]Segment{
		{label="−", name="Zoom the map out", key="map-zoom-out", tip="Zoom out (wheel down, or −)", disabled=zoom <= MAP_ZOOM_LEAST},
		{label="Fit", name="Fit the map", key="map-zoom-fit", tip="Show all the matches again (0, or double-click)", disabled=map_fitted(view^)},
		{label="+", name="Zoom the map in", key="map-zoom-in", tip="Zoom in (wheel up, or +); drag to move", disabled=zoom >= MAP_ZOOM_MOST},
	}
	pressed, group, ok := segments(app, ctx, "map-zoom-group", keys[:], ZOOM_KEY_WIDTH, key_height, .Action, ui.rgb(BODY))
	if ok { app.map_spread = {}; if pressed == 1 { view^ = {} } else { map_zoom_to(view, zoom/1.4 if pressed == 0 else zoom*1.4) } }
	_ = alicorn.position_child(ctx, group, alicorn.positioned(width-group_width(3, ZOOM_KEY_WIDTH)-8, 8))
}
