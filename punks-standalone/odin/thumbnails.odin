package main

import "core:hash"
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

// render_thumbnail takes width by height whether or not there is anything to
// draw yet, so a thumbnail arriving moves nothing. heard is the sound that plays,
// if it is this one; pointed is a place along it, or negative.
render_thumbnail :: proc(ctx: ^ui.UI, entry: Entry, width, height: f32, heard: Maybe(ui.Motion_Source), pointed: f32) {
	levels, ok := thumbnail_levels(entry.thumbnail)
	if !ok {
		_ = ui.box(ctx, key="thumbnail-none", width=width, height=height, fill=ui.NO_PAINT)
		return
	}
	stack := alicorn.container_begin(ctx, .Container, key="thumbnail-stack", style=ui.layout_style(width=width, height=height, clip=true))
	defer if stack != 0 { alicorn.container_end(ctx) }
	if c := ui.canvas(ctx, "thumbnail", width=width, height=height); c.open {
		wave, ink := ui.rgb(WAVE), ui.rgb(INK)
		_ = ui.motion_travel(ctx, c.node, sound_identity(entry.path))
		// Silence is this line alone, which tells it from a quiet sound.
		ui.line(&c, {0, 0.5}, {1, 0.5}, {wave.r, wave.g, wave.b, 0.28})
		peaks: [THUMBNAIL_BUCKETS][2]i16
		first, last := THUMBNAIL_BUCKETS, 0
		for level, i in levels {
			if level == 0 { continue }
			first, last = min(first, i), i+1
			// Lifted a little, or the tail of a drum would be no taller than the line.
			reach := i16(max(2.4/height, math.pow(f32(level)/255, 0.7)*0.96)*32767)
			peaks[i] = {-reach, reach}
		}
		if last > first {
			ui.canvas_transform_push(&c, {f32(first)/THUMBNAIL_BUCKETS, 0}, {f32(last-first)/THUMBNAIL_BUCKETS, 1})
			ui.canvas_waveform(&c, peaks[first:last], 0, 1, wave, 2, .Bars)
			ui.canvas_transform_pop(&c)
		}
		if pointed >= 0 { ui.line(&c, {pointed, 0}, {pointed, 1}, ink, 1) }
	}
	source, plays := heard.?
	if !plays || entry.seconds <= 0 { return }
	// It ends at the playhead and follows it, without the row being described.
	if c := ui.canvas(ctx, "thumbnail-heard", width=width, height=height); c.open {
		play := ui.rgb(PLAY)
		ui.rectangle(&c, {0, 0, 1, 1}, {play.r, play.g, play.b, 0.16})
		ui.canvas_inset_push(&c, 1, 0)
		ui.line(&c, {1, 0}, {1, 1}, play, 2)
		ui.canvas_inset_pop(&c)
		_ = alicorn.position_child(ctx, c.node, alicorn.positioned(0, 0))
		_ = ui.motion_follow(ctx, c.node, source, entry.seconds, 2*entry.seconds)
	}
}

// sound_identity is the number by which a sound's waveform is known wherever it is
// shown, so that it can be seen to go from one place to another.
sound_identity :: proc(path: string) -> u64 {
	return max(1, hash.fnv64a(transmute([]u8)path)) if len(path) > 0 else 0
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
