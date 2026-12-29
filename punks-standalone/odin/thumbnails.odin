package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Small waveforms of the listed sounds. The backend publishes a level per
// stretch of each file in the entry window; a row shows them as bars mirrored
// about its middle. Every thumbnail spans its whole file, so the shapes compare
// and the length beside them says how long each is.

THUMBNAIL_BUCKETS :: 48

thumbnail_levels :: proc(text: string) -> (levels: [THUMBNAIL_BUCKETS]u8, ok: bool) {
	if len(text) != 2*THUMBNAIL_BUCKETS { return }
	digit :: proc(c: u8) -> u8 { return c-'0' if c <= '9' else c-'a'+10 }
	for &level, index in levels { level = digit(text[2*index])<<4 | digit(text[2*index+1]) }
	return levels, true
}

// render_thumbnail takes width by height whether or not there is anything to
// draw yet, so a thumbnail arriving moves nothing.
render_thumbnail :: proc(ctx: ^ui.UI, entry: Entry, width, height: f32, color: alicorn.Color) {
	levels, ok := thumbnail_levels(entry.thumbnail)
	if !ok {
		_ = ui.text(ctx, "", key="thumbnail-none", style=ui.layout_style(width=width, height=height))
		return
	}
	if c := ui.canvas(ctx, "thumbnail", width=width, height=height); c.open {
		peaks: [THUMBNAIL_BUCKETS][2]i16
		for level, index in levels { peaks[index] = {-i16(level)*128, i16(level)*128} }
		ui.canvas_waveform(&c, peaks[:], 0, 1, color, width/THUMBNAIL_BUCKETS)
	}
}
