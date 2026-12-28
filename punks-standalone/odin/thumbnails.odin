package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Small waveforms of the listed sounds. The backend publishes a level per
// stretch of each file in the entry window; a row shows them as bars mirrored
// about its middle. Every thumbnail spans its whole file, so the shapes compare
// and the length beside them says how long each is.

THUMBNAIL_BUCKETS :: 48

Thumbnail_Shape :: struct {
	levels: [THUMBNAIL_BUCKETS]u8,
	color: alicorn.Color,
	width, height: f32,
}

Thumbnails :: struct {
	// The surfaces of the latest description, and what each should show.
	slots: [dynamic]struct { node: alicorn.Node_ID, shape: Thumbnail_Shape },
	drawn: map[alicorn.Node_ID]Thumbnail_Shape,
	build: u64,
	updates: u64,
}

thumbnails_destroy :: proc(v: ^Thumbnails) {
	delete(v.slots)
	delete(v.drawn)
}

thumbnail_levels :: proc(text: string) -> (levels: [THUMBNAIL_BUCKETS]u8, ok: bool) {
	if len(text) != 2*THUMBNAIL_BUCKETS { return }
	digit :: proc(c: u8) -> u8 { return c-'0' if c <= '9' else c-'a'+10 }
	for &level, index in levels { level = digit(text[2*index])<<4 | digit(text[2*index+1]) }
	return levels, true
}

// render_thumbnail takes width by height whether or not there is anything to
// draw yet, so a thumbnail arriving moves nothing.
render_thumbnail :: proc(app: ^App, ctx: ^ui.UI, entry: Entry, width, height: f32, color: alicorn.Color) {
	levels, ok := thumbnail_levels(entry.thumbnail)
	if !ok {
		_ = ui.text(ctx, "", key="thumbnail-none", style=ui.layout_style(width=width, height=height))
		return
	}
	v := &app.thumbnails
	if v.build != app.builds {
		clear(&v.slots)
		v.build = app.builds
	}
	node := ui.geometry_surface(ctx, "thumbnail", width=width, height=height)
	append(&v.slots, type_of(v.slots[0]){node=node, shape={levels=levels, color=color}})
}

// thumbnails_update uploads the shapes that changed, after layout.
thumbnails_update :: proc(app: ^App, rt: ^alicorn.Runtime) {
	v := &app.thumbnails
	// Rows that have scrolled away leave entries behind.
	if len(v.drawn) > 512 { clear(&v.drawn) }
	for slot in v.slots {
		surface, found := alicorn.gpu_surface_context(rt, slot.node)
		if !found { continue }
		shape := slot.shape
		shape.width, shape.height = surface.logical_bounds.w, surface.logical_bounds.h
		if shape.width <= 0 || shape.height <= 0 { continue }
		if surface.payload_revision != 0 && v.drawn[slot.node] == shape { continue }
		bars: [THUMBNAIL_BUCKETS]alicorn.GPU_Surface_Filled_Rectangle
		step := shape.width/THUMBNAIL_BUCKETS
		for level, index in shape.levels {
			// Silence stays visible as a line, so a short sound in a long file
			// reads as one.
			tall := max(1, f32(level)/255*shape.height)
			bars[index] = {bounds={f32(index)*step, (shape.height-tall)/2, step, tall}, color=shape.color}
		}
		if alicorn.gpu_surface_update_geometry_with_rectangles(rt, slot.node, bars[:], nil, nil) {
			v.drawn[slot.node] = shape
			v.updates += 1
		}
	}
}
