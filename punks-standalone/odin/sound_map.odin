package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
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
	peak_db, level_db: f64,
	levels: []u8,
}

Map_Point :: struct {
	index: int, // its row, or -1 while only others are listed
	rank: int,  // among those found, closest first
	id, name, path: string,
	attack_ms, tail_ms, active_ms, brightness_hz, low: f64,
	peak_db, level_db: f64,
	levels: []u8,
}

map_shape_of :: proc(p: Map_Point) -> Map_Shape {
	return {p.attack_ms, p.tail_ms, p.active_ms, p.brightness_hz, p.low, p.peak_db, p.level_db, p.levels}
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

// map_range is what the axes cover: what fits the matches, until the person moves
// the map. Then it stays, so that other matches do not move what they look at.
map_range :: proc(app: ^App) -> (r: Map_Range, ok: bool) {
	view := &app.map_view
	r = map_range_fitted(app) or_return
	if !map_fitted(view^) && view.range.of != {} && view.range.axes == r.axes { return view.range, true }
	view.range = r
	return r, true
}

@(private="file")
map_range_fitted :: proc(app: ^App) -> (r: Map_Range, ok: bool) {
	points := app.sound_map.points
	shape := app.state.similar.reference_shape
	measured := len(shape.levels) > 0
	r.axes = map_axes(app)
	if len(points) == 0 && !measured {
		// Until the reference is measured it is in the middle of nothing in particular.
		if !app.state.similar.listed { return }
		r.of = {{1, 4}, {1, 4}}
		return r, true
	}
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
	by_hand: bool, // a hand moved it since it was drawn, so nothing lags behind
	press_center: [2]f32,
	range: Map_Range, // what the axes covered when it was moved
}

MAP_ZOOM_MOST :: 24
MAP_ZOOM_LEAST :: 0.4

map_zoom :: proc(view: Map_View) -> f32 { return 1 if view.zoom <= 0 else view.zoom }

map_fitted :: proc(view: Map_View) -> bool { return map_zoom(view) == 1 && view.center == {} }

// map_zoom_to keeps what is at a place of the map there.
map_zoom_to :: proc(view: ^Map_View, wanted: f32, at := [2]f32{0.5, 0.5}) {
	old, from := map_zoom(view^), view.center
	next := clamp(wanted, min(MAP_ZOOM_LEAST, old), MAP_ZOOM_MOST)
	view.center += (at-0.5)*(1/old-1/next)
	view.zoom = next
	map_center_limit(view, from)
}

// map_center_limit keeps the map from being lost sight of. A or B may lie further
// out than that, and having gone there is no reason to be pulled back.
map_center_limit :: proc(view: ^Map_View, from: [2]f32) {
	for &c, axis in view.center { c = clamp(c, min(-1, from[axis]), max(1, from[axis])) }
}

// The map moves only when asked to: to all of the matches, to A and B, to one of
// them, or by hand. Choosing another sound never moves it.

map_fit :: proc(app: ^App) { app.map_view, app.map_spread = {}, {} }

// How far A and B stay from the edges when both are asked for, which is room for
// their names, and how near the map goes to two that are close together: the
// sounds around them should show too.
MAP_FRAME_PAD :: [2]f32{210, 64}
MAP_FRAME_MOST :: 6

// map_frame_pair shows A and B with what lies around them.
map_frame_pair :: proc(app: ^App, size: [2]f32) {
	pair := map_pair(app, size)
	r, ranged := map_range(app)
	if !ranged || !pair.a.exists || !pair.b.exists { return }
	view, inner, pads := &app.map_view, map_inner(size), MAP_FRAME_PAD
	a := (map_position(r, pair.a.shape, size)-map_from(size))/inner
	b := (map_position(r, pair.b.shape, size)-map_from(size))/inner
	zoom := f32(MAP_FRAME_MOST)
	for axis in 0..<2 {
		room := size[axis]-2*min(pads[axis], size[axis]*0.3)
		if span := abs(a[axis]-b[axis])*inner[axis]; span > 0 { zoom = min(zoom, room/span) }
	}
	view.zoom = max(zoom, 0.02)
	view.center = (a+b)/2-0.5-((size/2-map_from(size))/inner-0.5)/view.zoom
	app.map_spread = {}
}

// map_reveal moves the map just far enough to show one of them well inside it.
map_reveal :: proc(app: ^App, mark: Map_Mark, size: [2]f32) {
	low, high := map_bounds(size, app.map_scale)
	for axis in 0..<2 {
		pad := min(60, (high[axis]-low[axis])/3)
		app.map_view.center[axis] += (mark.true_at[axis]-clamp(mark.true_at[axis], low[axis]+pad, high[axis]-pad))/
			map_inner(size)[axis]/map_zoom(app.map_view)
	}
	app.map_spread = {}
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

// Map_Mark is A or B as the map shows it. What lies outside is marked at the edge,
// where the line between the two leaves the map, so that the mark tells the way.
Map_Mark :: struct {
	exists, away: bool,
	shape: Map_Shape,
	true_at, at: [2]f32, // where it lies, and where it is marked
	way: [2]f32, // to it from its mark, where it is away
	beyond: [2]f32,
}

Map_Pair :: struct {
	a, b: Map_Mark,
	b_index: int, // in points, or -1
	joined: bool,
	from, to: [2]f32, // the line between them, off their marks
}

MAP_AWAY :: 14 // the radius of a mark at the edge
MAP_AWAY_ARROW :: 9 // how far its arrow stands out
MAP_AWAY_GAP :: 2*MAP_AWAY+6

// map_bounds is where A and B are marked: within the edges, and clear of the keys
// above and the words of the axes at both ends.
map_bounds :: proc(size: [2]f32, scale: f32) -> (low, high: [2]f32) {
	edge := f32(MAP_AWAY+MAP_AWAY_ARROW+1)
	low = {edge, 8+(GROUP_KEY_HEIGHT+2*GROUP_PADDING)*scale+edge}
	high = {size.x-edge, size.y-8-32*scale-edge}
	for axis in 0..<2 {
		if high[axis] < low[axis] { low[axis], high[axis] = size[axis]/2, size[axis]/2 }
	}
	return
}

// map_clip is the part of a line within bounds, as shares of its length.
map_clip :: proc(from, to, low, high: [2]f32) -> (first, last: f32, ok: bool) {
	first, last = 0, 1
	way := to-from
	for axis in 0..<2 {
		if way[axis] == 0 {
			if from[axis] < low[axis] || from[axis] > high[axis] { return 0, 0, false }
			continue
		}
		enter, leave := (low[axis]-from[axis])/way[axis], (high[axis]-from[axis])/way[axis]
		if enter > leave { enter, leave = leave, enter }
		first, last = max(first, enter), min(last, leave)
	}
	return first, last, first <= last
}

// The edge as one line, clockwise from the upper left, along which marks make room
// for each other also around a corner.
@(private="file")
edge_along :: proc(low, high, at: [2]f32) -> f32 {
	w, h := high.x-low.x, high.y-low.y
	p := [2]f32{clamp(at.x, low.x, high.x), clamp(at.y, low.y, high.y)}
	top, right, bottom, left := p.y-low.y, high.x-p.x, high.y-p.y, p.x-low.x
	nearest := min(top, right, bottom, left)
	switch nearest {
	case top: return p.x-low.x
	case right: return w+p.y-low.y
	case bottom: return w+h+high.x-p.x
	}
	return 2*w+h+high.y-p.y
}

@(private="file")
edge_at :: proc(low, high: [2]f32, along: f32) -> [2]f32 {
	w, h := high.x-low.x, high.y-low.y
	if w+h <= 0 { return low }
	s := math.mod(along, 2*(w+h))
	if s < 0 { s += 2*(w+h) }
	if s <= w { return {low.x+s, low.y} }
	if s <= w+h { return {high.x, low.y+s-w} }
	if s <= 2*w+h { return {high.x-(s-w-h), high.y} }
	return {low.x, high.y-(s-2*w-h)}
}

// edge_between is how far it is along the edge from one place to another, the
// shorter way around.
@(private="file")
edge_between :: proc(low, high: [2]f32, from, to: f32) -> f32 {
	round := 2*(high.x-low.x+high.y-low.y)
	if round <= 0 { return 0 }
	way := math.mod(to-from, round)
	if way > round/2 { way -= round }
	if way < -round/2 { way += round }
	return way
}

@(private="file")
length_of :: proc(v: [2]f32) -> f32 { return math.sqrt(v.x*v.x+v.y*v.y) }

// map_marks finds the places of A and B on a map with those bounds.
map_marks :: proc(pair: ^Map_Pair, low, high: [2]f32) {
	a, b := &pair.a, &pair.b
	crossing := false
	if a.exists && b.exists && a.true_at != b.true_at {
		first, last: f32
		first, last, crossing = map_clip(a.true_at, b.true_at, low, high)
		if crossing {
			way := b.true_at-a.true_at
			if a.away { a.at = a.true_at+way*first }
			if b.away { b.at = a.true_at+way*last }
		}
	}
	marks := [2]^Map_Mark{a, b}
	if !crossing {
		// No line to go by: straight out from the middle of the map.
		for mark in marks {
			if !mark.exists || !mark.away { continue }
			middle := (low+high)/2
			way := mark.true_at-middle
			reach := max(f32)
			for axis in 0..<2 { if way[axis] != 0 { reach = min(reach, (high[axis]-low[axis])/2/abs(way[axis])) } }
			mark.at = middle+way*reach
		}
	}
	if a.away && b.away {
		from, to := edge_along(low, high, a.at), edge_along(low, high, b.at)
		if apart := edge_between(low, high, from, to); abs(apart) < MAP_AWAY_GAP {
			side := f32(1 if apart >= 0 else -1)
			short := (MAP_AWAY_GAP-abs(apart))/2*side
			a.at, b.at = edge_at(low, high, from-short), edge_at(low, high, to+short)
		}
	} else if a.exists && b.exists && a.away != b.away {
		// Near the edge the one that shows would be under the mark of the other.
		away, shown := a if a.away else b, b if a.away else a
		along := edge_along(low, high, away.at)
		side := f32(1 if edge_between(low, high, edge_along(low, high, shown.at), along) >= 0 else -1)
		for step := 0; step < 40 && length_of(away.at-shown.at) < MAP_RING+MAP_AWAY+10; step += 1 {
			along += 2*side
			away.at = edge_at(low, high, along)
		}
	}
	for mark in marks {
		if !mark.away { continue }
		way := mark.true_at-mark.at
		if far := length_of(way); far > 0 { mark.way = way/far }
	}
	if a.exists && b.exists && (crossing || !a.away && !b.away) {
		way := b.at-a.at
		off := [2]f32{MAP_AWAY if a.away else MAP_RING, MAP_AWAY if b.away else MAP_RING}
		if far := length_of(way); far > off[0]+off[1]+4 {
			pair.joined = true
			pair.from, pair.to = a.at+way*(off[0]/far), b.at-way*(off[1]/far)
		}
	}
}

// map_pair is A and B on the map as it is moved now.
map_pair :: proc(app: ^App, size: [2]f32) -> (pair: Map_Pair) {
	pair.b_index = -1
	r, ranged := map_range(app)
	if !ranged { return }
	low, high := map_bounds(size, app.map_scale)
	mark :: proc(app: ^App, r: Map_Range, shape: Map_Shape, size, low, high: [2]f32) -> Map_Mark {
		place := map_place(app.map_view, r, shape, size)
		outside := place.at.x < low.x || place.at.y < low.y || place.at.x > high.x || place.at.y > high.y
		return {exists=true, away=outside && !map_fitted(app.map_view), shape=shape, true_at=place.at, at=place.at, beyond=place.beyond}
	}
	shape := app.state.similar.reference_shape
	known := len(shape.levels) > 0
	if len(app.sound_map.points) == 0 && (known || len(app.state.similar.reference) > 0) {
		// The map is there before anything is known of A but what the deck shows.
		place := map_alone_at(size, app.map_scale)
		pair.a = {exists=true, true_at=place, at=place, shape=shape if known else Map_Shape{levels=deck_levels(app)}}
	} else if known {
		pair.a = mark(app, r, shape, size, low, high)
	}
	if map_current(app) {
		for p, i in app.sound_map.points {
			if map_chosen(app, p) && p.path != app.state.similar.reference {
				pair.b_index = i
				pair.b = mark(app, r, map_shape_of(p), size, low, high)
			}
		}
	}
	map_marks(&pair, low, high)
	return
}

// map_alone_at is where A waits while there is nothing else: in the middle, or higher
// where the words and the key under it would not fit.
map_alone_at :: proc(size: [2]f32, scale: f32) -> [2]f32 {
	middle := map_from(size)+map_inner(size)/2
	most := size.y-similar_state_height(scale)-MAP_RING-12
	return {middle.x, max(MAP_RING+6, min(middle.y, most))}
}

// deck_levels is the shape of A by the waveform in the deck.
@(private="file")
deck_levels :: proc(app: ^App) -> []u8 {
	LEVELS :: 8
	peaks := app.waveform.peaks
	if app.waveform.file != app.state.similar.reference || len(peaks) < LEVELS { return nil }
	levels := make([]u8, LEVELS, context.temp_allocator)
	most := 1
	loudest: [LEVELS]int
	for &level, i in loudest {
		for peak in peaks[i*len(peaks)/LEVELS:(i+1)*len(peaks)/LEVELS] { level = max(level, abs(int(peak[0])), abs(int(peak[1]))) }
		most = max(most, level)
	}
	for level, i in loudest { levels[i] = u8(level*255/most) }
	return levels
}

// The sounds found come to be seen outward from A, nearest first, over this long. Each
// takes a little longer or shorter than the next, by which sound it is, so that they
// do not march.
MAP_REVEAL_SPREAD :: 180
MAP_REVEAL_TRAVEL :: 6

@(private="file")
map_reveal_of :: proc(part: ui.Canvas_Part_ID, at, from: [2]f32, farthest: f32) -> ui.Canvas_Part_Show {
	way := at-from
	far := length_of(way)
	own := f32((u64(part)>>7)&0xff)/255
	share := far/max(1, farthest)
	return ui.canvas_part_reveal(
		delay=MAP_REVEAL_SPREAD*(0.85*share+0.15*own), duration=160+60*own, scale=0.75,
		offset=-way*(MAP_REVEAL_TRAVEL/max(1, far)))
}

MAP_PULSE_REACH :: 230
MAP_PULSE_LONG :: 1500
MAP_PULSE_EVERY :: 800
MAP_PULSE_END :: 300 // for what is under way when the results come
// A search that is answered sooner is not seen searching.
MAP_PULSE_WAIT :: 140

// map_pulse shows that sounds are being looked for: rings that leave A, one after the
// other, and the grid lighting up where they pass. When there are results the last
// ring runs out with A, that goes to its place. A search that was not seen searching
// has a quick ring instead, ahead of the sounds it uncovers. Alicorn keeps the time
// of all of it.
@(private="file")
map_pulse :: proc(app: ^App, ctx: ^ui.UI, a: Map_Mark, size: [2]f32, farthest: f32, by_hand: bool) {
	if !a.exists || a.away { return }
	who := sound_identity(app.state.similar.reference)
	busy := similar_busy(app)
	if busy { app.map_pulsed = who }
	if c := ui.canvas(ctx, "sound-map-pulse", width=size.x, height=size.y); c.open {
		_ = alicorn.position_child(ctx, c.node, alicorn.positioned(0, 0))
		ui.canvas_transform_push(&c, {0, 0}, {1/size.x, 1/size.y})
		map_rings(app, &c, a, size, farthest, by_hand, who, busy)
		ui.canvas_transform_pop(&c)
	}
}

@(private="file")
map_rings :: proc(app: ^App, c: ^ui.Canvas, a: Map_Mark, size: [2]f32, farthest: f32, by_hand: bool, who: u64, busy: bool) {
	ring :: proc(c: ^ui.Canvas, id: u64, a: Map_Mark, reach: f32, by_hand: bool, show: ui.Canvas_Part_Show) {
		ui.canvas_part_push(c, ui.Canvas_Part_ID(id), {a.at.x, a.at.y}, !by_hand, show)
		ui.ring(c, {a.at.x, a.at.y}, reach, ui.rgb(WAVE), 1.5)
		ui.canvas_part_pop(c)
	}
	if app.map_pulsed == who {
		start := f32(MAP_RING)/MAP_PULSE_REACH
		// Of what is under way the rest is seen. Anything new, as about A in another
		// place, is not.
		end := ui.canvas_part_pulse(MAP_PULSE_END, opacity=0)
		for i in 0..<2 {
			ring(c, who+u64(i)+1, a, MAP_PULSE_REACH, by_hand, ui.canvas_part_pulse(MAP_PULSE_LONG,
				2*MAP_PULSE_EVERY, MAP_PULSE_WAIT+f32(i)*MAP_PULSE_EVERY, opacity=0.5, scale=start) if busy else end)
		}
		// The dots of the grid that a ring reaches, when it does.
		for y := map_from(size).y; y <= size.y-map_to(size).y+1; y += 32 {
			for x := f32(MAP_MARGIN); x <= size.x-MAP_MARGIN+1; x += 32 {
				far := length_of([2]f32{x, y}-a.at)
				if far < MAP_RING || far > MAP_PULSE_REACH { continue }
				share := (far-MAP_RING)/(MAP_PULSE_REACH-MAP_RING)
				// A pulse slows down as it goes: this is when it has gone so far.
				when_there := MAP_PULSE_LONG*(1-math.pow(1-share, f32(1)/3))
				ui.canvas_part_push(c, ui.Canvas_Part_ID(who~(u64(x)<<20|u64(y)<<4|7)), {x, y},
					show=ui.canvas_part_pulse(500, MAP_PULSE_EVERY, MAP_PULSE_WAIT+when_there, opacity=0.75*(1-share)) if busy else end)
				ui.circle(c, {x, y}, 1.4, ui.rgb(WAVE))
				ui.canvas_part_pop(c)
			}
		}
	} else if len(app.sound_map.points) > 0 {
		reach := max(farthest, 2*MAP_RING)
		ring(c, who+3, a, reach, by_hand, ui.canvas_part_pulse(2*MAP_REVEAL_SPREAD, opacity=0.4, scale=MAP_RING/reach))
	}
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

// What can be pointed at on the map: every sound, by its identity, and two that are
// for the pointer only. Alicorn finds what is under the pointer and next to the
// current sound; see map_targets.
MAP_LINE :: ui.Canvas_Target_ID(1)
MAP_CROWD :: ui.Canvas_Target_ID(2)

// A sound on the map is a part of its drawing, by what file it is: when the map measures
// something else, or is fitted, each goes to its new place, with its rings and name.
// A and B are parts by the same rule, whatever list they are in.
map_part_of :: proc(path: string) -> ui.Canvas_Part_ID { return ui.Canvas_Part_ID(sound_identity(path)) }

// map_name_part is the name beside a mark. It is new when it names another sound.
map_name_part :: proc(which: u64, path: string) -> ui.Canvas_Part_ID { return ui.Canvas_Part_ID(sound_identity(path)~(which*0x9E3779B97F4A7C15)) }

map_target_of :: proc(p: Map_Point) -> ui.Canvas_Target_ID { return ui.Canvas_Target_ID(max(3, sound_identity(p.id))) }

// map_target_point is the sound that a target is.
map_target_point :: proc(app: ^App, target: ui.Canvas_Target_ID) -> (point: Map_Point, ok: bool) {
	if target <= MAP_CROWD || !map_current(app) { return }
	for p in app.sound_map.points { if map_target_of(p) == target { return p, true } }
	return
}

// map_hover_follow is the sound to show as pointed at: the one on the map, or the one
// whose row the pointer is over.
map_hover_follow :: proc(app: ^App, rt: ^alicorn.Runtime) {
	app.map_hover, app.map_hover_row = -1, -1
	if !app.state.similar.listed || !map_current(app) { return }
	app.map_hover_row = app.row_hover
	if app.row_hover >= 0 { for p in app.sound_map.points { if p.index == app.row_hover { app.map_hover = p.rank } } }
	if node, target := alicorn.canvas_hovered(rt); node != 0 && node == map_node(rt) {
		point, found := map_target_point(app, target)
		app.map_hover, app.map_hover_row = point.rank if found else -1, point.index if found else -1
	}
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
	point, near := map_target_point(app, alicorn.canvas_target_at(ui.runtime_of(window), map_node(ui.runtime_of(window)), resting))
	r, ranged := map_range(app)
	if !near || !ranged { return }
	crowd := map_crowd(app, map_place(app.map_view, r, map_shape_of(point), size).at, size)
	if crowd.count < 2 { return }
	crowd.open = true
	app.map_spread = crowd
	ui.invalidate(window, "crowded sounds were spread")
}

map_node :: proc(rt: ^alicorn.Runtime) -> alicorn.Node_ID {
	node, _ := alicorn.node_by_key(rt, alicorn.key_string("sound-map"), .Custom_Surface)
	return node
}

map_size :: proc(app: ^App, rt: ^alicorn.Runtime) -> (size: [2]f32, ok: bool) {
	if !app.state.similar.listed { return }
	info := alicorn.node_info(rt, map_node(rt)) or_return
	return {info.bounds.w, info.bounds.h}, true
}

map_current :: proc(app: ^App) -> bool {
	return app.sound_map.listing_revision == app.state.listing_revision
}

// map_pointer follows the pointer over the rows, whose sounds show on the map, and
// waits for it to rest on a crowd. What is done to the map itself comes from its
// canvas; see map_events.
map_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	rt := ui.runtime_of(window)
	hover := -1
	if app.state.similar.listed && map_current(app) && target != 0 {
		if row, listed := row_entry(app, rt, target); listed { hover = row.index }
	}
	if hover != app.row_hover {
		app.row_hover = hover
		ui.invalidate(window, "the pointer is over another row")
	}
	s := &app.map_spread
	if !s.open && s.due_ns == 0 && !settings_now(app).spread_map { return }
	node := map_node(rt)
	info, found := alicorn.node_info(rt, node)
	at := [2]f32{event.x-info.bounds.x, event.y-info.bounds.y}
	over := found && target == node && app.state.similar.listed && map_current(app)
	if s.open {
		if !over || length_of(at-s.middle) > map_spread_reach(s.count) {
			s^ = {}
			ui.invalidate(window, "the crowd was left")
		}
		return
	}
	near := false
	if over && !app.map_view.pressed { _, near = map_target_point(app, alicorn.canvas_target_at(rt, node, at)) }
	if moved := at-s.resting; !near { s.due_ns = 0 } else if s.due_ns == 0 || abs(moved.x) > 2 || abs(moved.y) > 2 {
		s.resting = at
		s.due_ns = alicorn.runtime_monotonic_now_ns(rt)+MAP_SPREAD_REST_NS
	}
	frequent_schedule(app, window)
}

// map_events does what was asked of the map: a press chooses a sound and plays it when
// it is let go, since it may become a drag of its file (see drag_out). A drag from
// anywhere else moves the map, and a second press on the ground or on the line between A and B
// fits the map to all of it or to the two. With Shift or Ctrl a drag draws around sounds
// to pick them; see picking.odin.
@(private="file")
map_events :: proc(app: ^App, c: ^ui.Canvas, size: [2]f32) {
	view := &app.map_view
	choose :: proc(app: ^App, target: ui.Canvas_Target_ID, audition: bool) {
		point, found := map_target_point(app, target)
		if !found { return }
		send(app, Command{op="choose", id=point.id, index=point.rank, listing_revision=app.sound_map.listing_revision, audition=audition})
		app.keyboard_selection = true // bring its row into view
	}
	for event in ui.canvas_event_next(c) {
		#partial switch event.kind {
		case .Press:
			view.pressed, view.press_center = !app.map_spread.open, view.center // nothing may move in a crowd
			if event.target < MAP_CROWD && event.click_count == 2 {
				if event.target == MAP_LINE { map_frame_pair(app, size) } else { map_fit(app) }
				view.press_center = view.center
			}
		case .Drag:
			if !view.pressed { continue }
			view.panning, view.by_hand = true, true
			view.center = view.press_center-(event.at-event.from)/map_inner(size)/map_zoom(view^)
			map_center_limit(view, view.press_center)
		case .Release:
			view.pressed, view.panning = false, false
			if event.target <= MAP_CROWD || event.dragged { continue }
			if event.modifiers.shift || event.modifiers.control || event.modifiers.super {
				// With the keys that select an area, a click is for one sound.
				pick_change(app, {event.target}, .Add if event.modifiers.shift else .Remove)
			} else { choose(app, event.target, settings_now(app).preview_on_click) }
		case .Area:
			if event.done { pick_change(app, ui.canvas_area_targets(c), event.operation) }
		case .Cancel:
			if view.panning { view.center = view.press_center }
			view.pressed, view.panning = false, false
		case .Current:
			choose(app, event.target, settings_now(app).preview_on_keys)
		case .Activate:
			choose(app, event.target, true)
		}
	}
}

// map_targets says where the sounds are, to be pointed at and gone to with the
// arrows. Of sounds in one place it is the closest match, which is the one drawn.
@(private="file")
map_targets :: proc(app: ^App, c: ^ui.Canvas, range: Map_Range, pair: Map_Pair, size: [2]f32) {
	s := app.map_spread
	reach := map_spread_reach(s.count)
	if s.open { _ = ui.canvas_target(c, MAP_CROWD, {s.middle.x, s.middle.y}, reach, layer=min(i32), pointer_only=true) } else if pair.joined {
		// The line is thin and sounds reach far, so on it only a sound right there counts.
		ui.canvas_part_between_push(c, map_part_of(app.state.similar.reference) if !pair.a.away else 0, map_part_of(app.sound_map.points[pair.b_index].path) if !pair.b.away else 0)
		_ = ui.canvas_target_line(c, MAP_LINE, {pair.from.x, pair.from.y}, {pair.to.x, pair.to.y}, 6, layer=min(i32), pointer_only=true)
		ui.canvas_part_pop(c)
	}
	spots := map_spread_spots(app, s, size) if s.open else {}
	points: for p, i in app.sound_map.points {
		place := map_place(app.map_view, range, map_shape_of(p), size)
		at, radius := place.at, MAP_GLYPH.x/2
		if s.open {
			for member, m in s.members[:s.count] { if member == i { at, radius = spots[m], MAP_RING-2; break } }
			if at == place.at && length_of(at-s.middle) < reach { continue points } // the crowd covers it
		} else if !place.shown && at.x >= 0 && at.y >= 0 && at.x <= size.x && at.y <= size.y { continue }
		if at == place.at { ui.canvas_part_push(c, map_part_of(p.path), {at.x, at.y}) }
		_ = ui.canvas_target(c, map_target_of(p), {at.x, at.y}, radius, p.name, -i32(i), pointer_only=p.index < 0)
		if at == place.at { ui.canvas_part_pop(c) }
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
	app.map_view.by_hand = true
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
		if map_chosen(app, p) { ui.ring(c, {spot.x, spot.y}, MAP_RING-2, ui.rgb(CAND), 2) }
		if p.rank == app.map_hover {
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
	part: ui.Canvas_Part_ID,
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
	return {text=text, key=key, bounds={clamp(x, 6, max(6, width-6-w)), max(2, y), w, h}}
}

// name_place lets a name go with its mark, and to its other side where that is.
@(private="file")
name_place :: proc(c: ^ui.Canvas, label: ^Map_Label, part, mark: ui.Canvas_Part_ID, moves: bool) {
	label.part = part
	_ = ui.canvas_part(c, part, {label.bounds.x, label.bounds.y}, moves, mark)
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

// away_draw is the arrow of a mark at the edge. The mark itself is a key; see
// map_away_keys.
@(private="file")
away_draw :: proc(c: ^ui.Canvas, mark: Map_Mark, color: ui.Color) {
	tip := mark.at+mark.way*(MAP_AWAY+MAP_AWAY_ARROW)
	across, back := [2]f32{mark.way.y, -mark.way.x}*5, tip-mark.way*5
	ui.polyline(c, {{back.x+across.x, back.y+across.y}, {tip.x, tip.y}, {back.x-across.x, back.y-across.y}}, color, 2)
}

// map_away_keys are the marks of A and B at the edge: each names the sound, says
// how it differs from what the map shows, and brings it into view.
@(private="file")
map_away_keys :: proc(app: ^App, ctx: ^ui.UI, range: Map_Range, pair: Map_Pair, size: [2]f32) {
	low, high := map_bounds(size, app.map_scale)
	for mark, i in ([2]Map_Mark{pair.a, pair.b}) {
		if !mark.away { continue }
		letter := "A" if i == 0 else "B"
		name := path_basename(app.state.similar.reference) if i == 0 else app.sound_map.points[pair.b_index].name
		ways := make([dynamic]string, 0, 2, context.temp_allocator)
		for axis, direction in range.axes {
			at := mark.true_at[direction]
			if at >= low[direction] && at <= high[direction] { continue }
			words := map_axis_words[axis]
			// Of the ends, the one it is past.
			append(&ways, words.more if map_more_first(axis, direction) == (at < low[direction]) else words.less)
		}
		box: alicorn.Node_ID
		if ui.row(ctx, key=fmt.tprintf("map-away-%s", letter), width=2*MAP_AWAY, height=2*MAP_AWAY) {
			box = ui.current_container(ctx)
			if key_button(app, ctx, fmt.tprintf("Show %s on the map", letter), "map-away-a" if i == 0 else "map-away-b", 2*MAP_AWAY, 2*MAP_AWAY,
				{label=letter, tip=fmt.tprintf("%s  %s. %s than what is shown. Press to go there.", letter, name, strings.join(ways[:], ", ", context.temp_allocator))},
				AWAY_A if i == 0 else AWAY_B) {
				map_reveal(app, mark, size)
				// The key goes away, and the arrows should go on from match to match.
				_ = alicorn.focus(ctx.runtime, app.list_node)
			}
		}
		_ = alicorn.position_child(ctx, box, alicorn.positioned(mark.at.x-MAP_AWAY, mark.at.y-MAP_AWAY))
	}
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
	app.map_scale = scale
	range: Map_Range
	ranged: bool
	pair: Map_Pair
	labels: [3]Map_Label
	label_count := 0
	sounds, marks: ui.Node_ID
	farthest: f32 // of the sounds, from A
	by_hand := false
	chosen, hovered := -1, -1 // the marker of the chosen one is drawn over it
	if c := ui.canvas(ctx, "sound-map", width=width, height=height); c.open {
		sounds = c.node
		node, target := ui.canvas_hovered(ctx)
		point: Map_Point
		if node == c.node { point, _ = map_target_point(app, target) }
		drag_out(app, ctx, point.path, target=target)
		selected: ui.Canvas_Target_ID
		if map_current(app) {
			for p in app.sound_map.points { if map_chosen(app, p) { selected = map_target_of(p) } }
		}
		_ = ui.canvas_targets(&c, {label="Map of similar sounds", description="The list has the same sounds, closest first",
			current=selected, reach=MAP_REACH-MAP_GLYPH.x/2,
			area={shape=.Outline, with_modifier=true, color=ui.rgb(HOVER)}})
		// First, since it can move the map.
		map_events(app, &c, size)
		by_hand = app.map_view.by_hand
		app.map_view.by_hand = false
		range, ranged = map_range(app)
		pair = map_pair(app, size)
		chosen = pair.b_index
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
			// A is drawn over these, and may not be one of them. It goes with them.
			if pair.a.exists && !pair.a.away { _ = ui.canvas_part(&c, map_part_of(app.state.similar.reference), {pair.a.at.x, pair.a.at.y}, !by_hand) }
			from := pair.a.at if pair.a.exists else size/2
			for p in app.sound_map.points { farthest = max(farthest, length_of(map_place(view, range, map_shape_of(p), size).at-from)) }
			// Closest first: a sound gets its shape where nothing closer has.
			taken := make([dynamic][2]f32, 0, 64, context.temp_allocator)
			for p, i in app.sound_map.points {
				place := map_place(view, range, map_shape_of(p), size)
				at := place.at
				if p.rank == app.map_hover { hovered = i }
				part := map_part_of(p.path)
				ui.canvas_part_push(&c, part, {at.x, at.y}, moves=!by_hand, show=map_reveal_of(part, at, from, farthest))
				defer ui.canvas_part_pop(&c)
				// One outside is only seen on its way there.
				if !place.shown && at.x >= 0 && at.y >= 0 && at.x <= width && at.y <= height { continue }
				wave.a = 1-0.55*f32(i)/f32(max(1, len(app.sound_map.points)-1))
				if p.index < 0 { wave.a *= 0.35 } // others are picked
				if place.beyond != {} {
					ui.circle(&c, {at.x, at.y}, MAP_DOT, wave)
					beyond_draw(&c, at, place.beyond, wave)
					continue
				}
				free := len(p.levels) > 0 && place.shown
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
			if map_current(app) { map_targets(app, &c, range, pair, size) }
		}
		ui.canvas_transform_pop(&c)
	}
	map_pulse(app, ctx, pair.a, size, farthest, by_hand)
	// What the pointer and the selection change is drawn over the sounds, on its own,
	// so that the sounds stay as they are.
	if c := ui.canvas(ctx, "sound-map-marks", width=width, height=height); c.open {
		marks = c.node
		_ = alicorn.position_child(ctx, c.node, alicorn.positioned(0, 0))
		ui.canvas_parts_with(&c, sounds)
		ui.canvas_transform_push(&c, {0, 0}, {1/width, 1/height})
		if ranged {
			view := app.map_view
			if hovered >= 0 && hovered != chosen && !app.map_spread.open {
				p := app.sound_map.points[hovered]
				if place := map_place(view, range, map_shape_of(p), size); place.shown {
					part := map_part_of(p.path)
					ui.canvas_part_push(&c, part, {place.at.x, place.at.y}, moves=!by_hand)
					ui.ring(&c, {place.at.x, place.at.y}, MAP_RING, ui.rgb(HOVER), 1.5)
					ui.canvas_part_pop(&c)
					labels[label_count] = map_label(ctx, p.name, "map-label-hover", place.at, .Above, width)
					name_place(&c, &labels[label_count], map_name_part(3, p.path), part, !by_hand)
					label_count += 1
				}
			}
			a, b := pair.a, pair.b
			a_shown, b_shown := a.exists && !a.away, b.exists && !b.away
			// What is marked at the edge is no part: the mark tells a way, not a place.
			a_part, b_part: ui.Canvas_Part_ID
			if a_shown {
				a_part = map_part_of(app.state.similar.reference)
				_ = ui.canvas_part(&c, a_part, {a.at.x, a.at.y}, !by_hand)
			}
			if b_shown {
				b_part = map_part_of(app.sound_map.points[chosen].path)
				_ = ui.canvas_part(&c, b_part, {b.at.x, b.at.y}, !by_hand)
			}
			// A and B are named on their outer sides, so that the names stay apart
			// however close the sounds are, and off the line between them.
			side := Map_Side.Left
			a_lower := false
			if a.exists && b.exists {
				if b.at.x < a.at.x { side = .Right }
				a_lower = a.at.y > b.at.y
			}
			if pair.joined {
				// From one middle to the other, under their discs, so that it meets them
				// from whatever side they come to be.
				from, to := pair.from if a.away else a.at, pair.to if b.away else b.at
				ui.canvas_part_between_push(&c, a_part, b_part)
				// White at A and orange at B, like their rings; quieter where it goes on
				// past the edge.
				from_a, to_b := ui.rgb(FOCUS), ui.rgb(CAND)
				from_a.a = 0.55
				if a.away || b.away { from_a.a, to_b.a = 0.35, 0.6 }
				ui.canvas_gradient_push(&c, {from.x, from.y}, {to.x, to.y}, {from_a, to_b})
				ui.line(&c, {from.x, from.y}, {to.x, to.y}, ui.rgb(FOCUS), 1.5)
				ui.canvas_gradient_pop(&c)
				ui.canvas_part_pop(&c)
			}
			if a.away { away_draw(&c, a, ui.rgb(FOCUS)) }
			if b.away { away_draw(&c, b, ui.rgb(CAND)) }
			status := app.state.playback.status
			heard := app.state.playback.file if status == "playing" || status == "paused" else ""
			// Two that overlap are drawn as one: both rings whole, the name of each on
			// its own side. Neither is moved.
			apart := b.at-a.at
			distance := math.sqrt(apart.x*apart.x+apart.y*apart.y)
			together := a_shown && b_shown && distance < 2*MAP_RING
			same := together && distance < MAP_SAME
			b_ring := f32(MAP_RING+5 if same else MAP_RING)
			disc :: proc(c: ^ui.Canvas, place: Map_Mark, ring: f32) {
				ui.circle(c, {place.at.x, place.at.y}, ring, ui.rgb(PAPER))
			}
			rings :: proc(c: ^ui.Canvas, place: Map_Mark, ring: f32, color: ui.Color, playing: bool, playing_ring: f32) {
				ui.ring(c, {place.at.x, place.at.y}, ring, color, 2.5)
				if place.beyond != {} { beyond_draw(c, place.at+place.beyond*ring, place.beyond, color) }
				if playing { ui.ring(c, {place.at.x, place.at.y}, playing_ring, ui.rgb(PLAY), 1.5) }
			}
			outer := f32(MAP_RING+10 if same else MAP_RING+5)
			if a_shown {
				ui.canvas_part_push(&c, a_part, {a.at.x, a.at.y})
				ui.glow(&c, {a.at.x, a.at.y}, 3.2*MAP_RING, {1, 1, 1, 0.10})
				disc(&c, a, MAP_RING)
				ui.canvas_part_pop(&c)
			}
			if b_shown {
				ui.canvas_part_push(&c, b_part, {b.at.x, b.at.y})
				disc(&c, b, b_ring)
				ui.canvas_part_pop(&c)
			}
			if a_shown && !same {
				ink := ui.rgb(WAVE)
				if together { ink.a = 0.4 }
				ui.canvas_part_push(&c, a_part, {a.at.x, a.at.y})
				glyph_draw(&c, a.at, a.shape.levels, ink)
				ui.canvas_part_pop(&c)
			}
			if b_shown {
				ui.canvas_part_push(&c, b_part, {b.at.x, b.at.y})
				glyph_draw(&c, b.at, b.shape.levels, ui.rgb(WAVE))
				ui.canvas_part_pop(&c)
			}
			if a_shown {
				reference := app.state.similar.reference
				ui.canvas_part_push(&c, a_part, {a.at.x, a.at.y})
				rings(&c, a, MAP_RING, ui.rgb(FOCUS), len(heard) > 0 && heard == reference, outer)
				ui.canvas_part_pop(&c)
				labels[label_count] = map_label(ctx, fmt.tprintf("A  %s", path_basename(reference)), "map-label-a", a.at, side, width, a_lower, outer+3)
				name_place(&c, &labels[label_count], map_name_part(1, reference), a_part, !by_hand)
				ui.canvas_part_between_push(&c, a_part, labels[label_count].part)
				leader_draw(&c, a.at, outer, labels[label_count].bounds, ui.rgb(FOCUS))
				ui.canvas_part_pop(&c)
				label_count += 1
			}
			if b_shown {
				ui.canvas_part_push(&c, b_part, {b.at.x, b.at.y})
				rings(&c, b, b_ring, ui.rgb(CAND), len(heard) > 0 && heard == app.state.selected.path, outer)
				ui.canvas_part_pop(&c)
				labels[label_count] = map_label(ctx, fmt.tprintf("B  %s", app.sound_map.points[chosen].name), "map-label-b", b.at, .Left if side == .Right else .Right, width, !a_lower, outer+3)
				name_place(&c, &labels[label_count], map_name_part(2, app.sound_map.points[chosen].path), b_part, !by_hand)
				ui.canvas_part_between_push(&c, b_part, labels[label_count].part)
				leader_draw(&c, b.at, outer, labels[label_count].bounds, ui.rgb(CAND))
				ui.canvas_part_pop(&c)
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
			ui.canvas_part_push(&c, label.part, {b.x, b.y})
			ui.rectangle(&c, {b.x-4, b.y-1, b.w+8, b.h+2}, {0.047, 0.051, 0.055, 0.82})
			ui.canvas_part_pop(&c)
		}
		ui.canvas_transform_pop(&c)
	}
	for label in labels[:label_count] {
		text := ui.positioned_text(ctx, label.text, label.bounds.x, label.bounds.y, key=label.key, size=SIZE_META, color=ui.rgb(INK),
			max_width=label.bounds.w+2, text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=600})
		if label.part != 0 { _ = ui.motion_with_part(ctx, text, marks, label.part) }
	}
	// Under A, which is in the middle while it is alone; else under the sounds.
	alone := len(app.sound_map.points) == 0
	if alone || similar_busy(app) && app.state.similar.status != "searching" {
		room := min(width-24, STATE_WIDTH*scale*1.4)
		state: ui.Node_ID
		if ui.column(ctx, key="map-state", width=room) {
			state = ui.current_container(ctx)
			render_similar_state(app, ctx, room)
		}
		y := min(map_alone_at(size, scale).y+MAP_RING+24*scale, height-similar_state_height(scale)-4) if alone else height-map_to(size).y-30*scale
		_ = alicorn.position_child(ctx, state, alicorn.positioned((width-room)/2, y))
	}
	if !ranged || alone { return }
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
	if !app.map_spread.open { map_away_keys(app, ctx, range, pair, size) }
	map_axis_keys(app, ctx, range, top, width, base, scale)
	map_zoom_keys(app, ctx, pair, size, scale)
}

@(rodata, private="file")
axis_keys := [2]string{"map-axis-x", "map-axis-y"}

// map_axis_keys name what each axis measures, and offer the other measurements.
@(private="file")
map_axis_keys :: proc(app: ^App, ctx: ^ui.UI, range: Map_Range, top: string, width, base, scale: f32) {
	for axis, direction in range.axes {
		words := map_axis_words[axis]
		way := "across" if direction == 0 else "up"
		key_width := text_width(ctx.runtime, words.name, SIZE_CONTROL*scale, 600)+20+OPENS_SIZE+6
		if ui.row(ctx, key=fmt.tprintf("map-axis-%d", direction), width=key_width, height=24*scale) {
			box := ui.current_container(ctx)
			if key_button(app, ctx, fmt.tprintf("Measure %s: %s", way, words.name), axis_keys[direction], key_width, 24*scale,
				{label=words.name, opens=true, tip=fmt.tprintf("The map goes %s by %s. Press to measure something else.", way, words.tip)}) {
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
	map_fit(app)
}

PAIR_KEY_WIDTH :: 38

@(private="file")
map_zoom_keys :: proc(app: ^App, ctx: ^ui.UI, pair: Map_Pair, size: [2]f32, scale: f32) {
	view := &app.map_view
	zoom := map_zoom(view^)
	key_height := GROUP_KEY_HEIGHT*scale
	keys := [?]Segment{
		{label="−", name="Zoom the map out", key="map-zoom-out", tip="Zoom out (wheel down, or −)", disabled=zoom <= MAP_ZOOM_LEAST},
		{label="Fit", name="Fit the map", key="map-zoom-fit", tip="Show all the matches again (0, or double-click)", disabled=map_fitted(view^)},
		{label="A–B", name="Fit the comparison", key="map-zoom-pair", tip="Show A and B, with what lies around them (Shift+F, or double-click the line between them)", disabled=!pair.a.exists || !pair.b.exists, width=PAIR_KEY_WIDTH*scale},
		{label="+", name="Zoom the map in", key="map-zoom-in", tip="Zoom in (wheel up, or +); drag to move, with Shift to draw around sounds and pick them", disabled=zoom >= MAP_ZOOM_MOST},
	}
	pressed, group, ok := segments(app, ctx, "map-zoom-group", keys[:], ZOOM_KEY_WIDTH, key_height, .Action, ui.rgb(BODY))
	if ok {
		app.map_spread = {}
		switch pressed {
		case 0: map_zoom_to(view, zoom/1.4)
		case 1: map_fit(app)
		case 2: map_frame_pair(app, size)
		case 3: map_zoom_to(view, zoom*1.4)
		}
	}
	_ = alicorn.position_child(ctx, group, alicorn.positioned(size.x-group_width(3, ZOOM_KEY_WIDTH)-PAIR_KEY_WIDTH*scale-8, 8))
}
