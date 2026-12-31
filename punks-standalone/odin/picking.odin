package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import nf "alicorn:kit/number_field"

// Picking takes a neighbourhood of the map to work with: an outline drawn around
// some of the sounds, or everything within a distance of the chosen one. The list
// then has only those, to step through, mark or drag out together, until they are
// cleared or another reference is searched with.
//
// The backend keeps which they are, by file. Moving the map or measuring by other
// qualities changes nothing about them. See the command "pick".

// Picking is the way in without a pointer: how far to reach, in hundredths of the
// lower side of the map as it is shown, and from where that was last measured.
Picking :: struct {
	field: nf.State,
	reach: f64, // 0 until used
	from: string,
}

PICK_REACH :: 15

picking_destroy :: proc(p: ^Picking) {
	nf.destroy(&p.field)
	delete(p.from)
	p^ = {}
}

picked :: proc(app: ^App) -> bool { return app.state.similar.listed && app.state.similar.picked > 0 }

// map_chosen is whether a sound of the map is the selected one.
map_chosen :: proc(app: ^App, p: Map_Point) -> bool { return p.index >= 0 && i64(p.index) == app.state.selected_index }

pick_send :: proc(app: ^App, ranks: []int, path := "") {
	send(app, Command{op="pick", picks=ranks, path=path, listing_revision=app.sound_map.listing_revision})
	app.keyboard_selection = true // the row of the chosen one may be another now
}

pick_clear :: proc(app: ^App) { pick_send(app, nil) }

// pick_change adds sounds to those picked, or takes them away. With none picked all
// are listed, so those are what is taken away from.
pick_change :: proc(app: ^App, targets: []ui.Canvas_Target_ID, operation: ui.Canvas_Area_Operation) {
	if !map_current(app) { return }
	ranks := make([dynamic]int, 0, len(app.sound_map.points), context.temp_allocator)
	found := false
	for p in app.sound_map.points {
		inside := false
		for id in targets { if id == map_target_of(p) { inside = true; break } }
		found |= inside
		listed := p.index >= 0 && (operation == .Remove || operation == .Add && picked(app))
		if operation == .Remove { inside = listed && !inside } else { inside |= listed }
		if inside { append(&ranks, p.rank) }
	}
	if found { pick_send(app, ranks[:]) }
}

// pick_near picks what lies within the reach of a sound, as far as the map shows it.
pick_near :: proc(app: ^App, rt: ^alicorn.Runtime, path: string) {
	size, shown := map_size(app, rt)
	if !shown || !map_current(app) || len(path) == 0 { return }
	p := &app.picking
	if p.reach == 0 { p.reach = PICK_REACH }
	for point in app.sound_map.points {
		if point.path != path { continue }
		near := alicorn.canvas_targets_within(rt, map_node(rt), map_target_of(point), f32(p.reach)/100*min(size.x, size.y))
		ranks := make([dynamic]int, 0, len(near), context.temp_allocator)
		for other in app.sound_map.points {
			for id in near { if id == map_target_of(other) { append(&ranks, other.rank); break } }
		}
		if len(ranks) == 0 { return }
		if p.from != path {
			delete(p.from)
			p.from = strings.clone(path)
		}
		pick_send(app, ranks[:], path)
		return
	}
}

PICK_KEY_HEIGHT :: 26

// render_picked says over the list how many are picked, and what can be done with all
// of them. It is a handle too: dragged into another application it takes them all.
render_picked :: proc(app: ^App, ctx: ^ui.UI) {
	if !picked(app) { return }
	similar := app.state.similar
	scale := text_scale(ctx.runtime)
	key := PICK_KEY_HEIGHT*scale
	if ui.row(ctx, key="picked-row", height=key+12, padding=6, gap=6, align=.Center, clip=true, label="Picked sounds") {
		paths := make([dynamic]string, 0, similar.picked, context.temp_allocator)
		if map_current(app) { for p in app.sound_map.points { if p.index >= 0 { append(&paths, p.path) } } }
		drag_out(app, ctx, ..paths[:])
		count := fmt.tprintf("%d of %d", similar.picked, similar.found)
		_ = say(ctx, .Strong, count, "picked-count", grow=1)
		_ = alicorn.semantic_description(ctx, .Status, fmt.tprintf("%s sounds picked", count))
		_ = ui.semantic_live_region(ctx, .Polite)
		_ = alicorn.tooltip(ctx, "Only the sounds you picked are listed. Up and Down go through them; drag from here to take them all.")
		p := &app.picking
		if p.from == app.state.selected.path && len(p.from) > 0 {
			_ = say(ctx, .Note, "within", "picked-within")
			change := number_key(ctx, &p.field, "Reach on the map", "picked-reach", p.reach, {minimum=1, maximum=100, step=1, integer=true, unit="%"},
				52*scale, key, "How far from B to reach, as a share of the lower side of the map. Drag, type, or use the arrow keys.")
			if change.kind != .None && change.value != p.reach {
				p.reach = change.value
				pick_near(app, ctx.runtime, app.state.selected.path)
			}
		}
		all := similar.picked_favorites == similar.picked
		if key_button(app, ctx, "Remove the picked sounds from favorites" if all else "Add the picked sounds to favorites", "picked-favorite", key+4, key,
			{glyph=.Star if all else .Star_Outline, tip="Remove all of these from favorites" if all else "Add all of these to favorites"}, SOFT) {
			send(app, Command{op="favorite_picked", after=!all})
		}
		if key_button(app, ctx, "List all the matches again", "picked-clear", 48*scale, key, {label="All", tip="List all the matches again (Esc)"}, SOFT) {
			pick_clear(app)
		}
	}
	rule(ctx, "picked-rule")
}
