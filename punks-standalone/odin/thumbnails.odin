package main

import "core:math"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Small waveforms of the listed sounds. The backend publishes a level per
// stretch of each file in the entry window; a row shows them as bars mirrored
// about its middle. Every thumbnail spans its whole file, so the shapes compare
// and the length beside them says how long each is.

THUMBNAIL_BUCKETS :: 480

thumbnail_levels :: proc(text: string) -> (levels: [THUMBNAIL_BUCKETS]u8, ok: bool) {
	if len(text) != 2*THUMBNAIL_BUCKETS { return }
	digit :: proc(c: u8) -> u8 { return c-'0' if c <= '9' else c-'a'+10 }
	for &level, index in levels { level = digit(text[2*index])<<4 | digit(text[2*index+1]) }
	return levels, true
}

// One bar in this many whole units, so that all are drawn equally thick.
THUMBNAIL_PITCH :: 3

// render_thumbnail takes width by height whether or not there is anything to
// draw yet, so a thumbnail arriving moves nothing. played and pointed are places
// along it, or negative.
render_thumbnail :: proc(ctx: ^ui.UI, entry: Entry, width, height, played, pointed: f32) {
	levels, ok := thumbnail_levels(entry.thumbnail)
	if !ok {
		_ = ui.text(ctx, "", key="thumbnail-none", style=ui.layout_style(width=width, height=height))
		return
	}
	if c := ui.canvas(ctx, "thumbnail", width=width, height=height); c.open {
		wave, play, ink := ui.rgb(WAVE), ui.rgb(PLAY), ui.rgb(INK)
		if played >= 0 { ui.rectangle(&c, {0, 0, played, 1}, {play.r, play.g, play.b, 0.16}) }
		// Silence is this line alone, which tells it from a quiet sound.
		ui.line(&c, {0, 0.5}, {1, 0.5}, {wave.r, wave.g, wave.b, 0.28})
		count := clamp(int(width/THUMBNAIL_PITCH), 12, THUMBNAIL_BUCKETS)
		for bar in 0..<count {
			from, to := bar*THUMBNAIL_BUCKETS/count, max((bar+1)*THUMBNAIL_BUCKETS/count, bar*THUMBNAIL_BUCKETS/count+1)
			loudest := u8(0)
			for level in levels[from:to] { loudest = max(loudest, level) }
			if loudest == 0 { continue }
			// Lifted a little, or the tail of a drum would be no taller than the line.
			half := max(1.2/height, math.pow(f32(loudest)/255, 0.7)*0.48)
			x := (f32(bar)*THUMBNAIL_PITCH+1)/width
			ui.line(&c, {x, 0.5-half}, {x, 0.5+half}, wave, 2)
		}
		if played >= 0 { ui.line(&c, {played, 0}, {played, 1}, play, 2) }
		if pointed >= 0 { ui.line(&c, {pointed, 0}, {pointed, 1}, ink, 1) }
	}
}

// thumbnail_peaks is the thumbnail as a waveform, for where the sound itself has
// not been loaded yet.
thumbnail_peaks :: proc(text: string) -> [][2]i16 {
	levels, ok := thumbnail_levels(text)
	if !ok { return nil }
	peaks := make([][2]i16, THUMBNAIL_BUCKETS, context.temp_allocator)
	for level, index in levels { peaks[index] = {-i16(level)*128, i16(level)*128} }
	return peaks
}
