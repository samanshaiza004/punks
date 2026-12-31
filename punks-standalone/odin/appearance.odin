package main

import "core:math"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The look of a recorder at night: near-black surfaces, off-white ink, mint for
// recorded sound, and one orange for what is chosen or playing.

BODY    :: u32(0x141517)
PAPER   :: u32(0x0C0D0E) // the list and the waveform wells
KEY     :: u32(0x202224)
INK     :: u32(0xECEBE6)
INK_2   :: u32(0xA6A8AA)
INK_OFF :: u32(0x7C8085) // disabled only, and still to be read
EDGE    :: u32(0x73777C) // boundaries of controls
RULE    :: u32(0x2C2F32) // dividers, which carry no information
THUMB   :: u32(0x73777C)
PLAY    :: u32(0xFF6A2B) // chosen, playing, and the playhead
ON_PLAY :: u32(0x160803) // ink on that
WAVE    :: u32(0x9FFFC0) // recorded sound
REF     :: INK           // reference A
CAND    :: PLAY          // candidate B
HOVER   :: u32(0x8A8E92) // what the pointer is on, elsewhere
FOCUS   :: u32(0xFFFFFF)
DANGER  :: u32(0xFF8F7F)

// Alicorn reads an all-zero fill as "the theme's surface", so no paint needs
// a color that differs from it.
CLEAR :: alicorn.Color{1, 1, 1, 0}

ROW_HEIGHT        :: 34 // comfortable; see row_height
FOLDER_ROW_HEIGHT :: 28
TAB_BAR_HEIGHT :: 36
TITLE_HEIGHT      :: 40
STATUS_HEIGHT     :: 22
SIDEBAR_WIDTH     :: 200
// Narrower than this there is no room for the folder sidebar.
SIDEBAR_MIN_WINDOW :: 720
KEY_RADIUS        :: 4

SIZE_IDENTITY :: 22
SIZE_NAME     :: 18
SIZE_ROW      :: 14.5
SIZE_CONTROL  :: 13
SIZE_META     :: 12
SIZE_LABEL    :: 11
SIZE_FOLDER   :: 13.5
SIZE_TIME     :: 17 // the figures in the time window

Glyph :: enum { Previous, Play, Pause, Stop, Next, Up, Back, Forward, Star, Star_Outline, Loop, Similar, Pin, Pinned, Gear, Down }
Glyph_Ink :: enum { Ink, Quiet, Off, On_Play, Play }
glyph_inks := [Glyph_Ink]u32{.Ink=INK, .Quiet=INK_2, .Off=INK_OFF, .On_Play=ON_PLAY, .Play=PLAY}
GLYPH_SIZE :: 14

punks_styles_ensure :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.theme != 0 { return }
	app.theme = alicorn.style_theme_register(rt, punks_theme())
	app.list_theme = alicorn.style_theme_register(rt, list_theme())
	app.lens_theme = alicorn.style_theme_register(rt, lens_theme())
	for glyph in Glyph {
		for color, ink in glyph_inks {
			app.glyphs[glyph][ink] = glyph_image(rt, glyph, color)
		}
	}
}

punks_theme :: proc() -> alicorn.Style_Theme {
	theme := alicorn.DEFAULT_STYLE_THEME
	for hex, role in ([alicorn.Style_Color_Role]u32{
		.Window_Background=BODY, .Surface=KEY, .Subtle_Surface=BODY, .Editor_Background=PAPER,
		.Text=INK, .Muted_Text=INK_2, .Accent=PLAY, .Accent_Hover=PLAY, .Accent_Pressed=PLAY,
		.Accent_Text=ON_PLAY, .Selection=0, .Focus=FOCUS, .Semantic_Focus=FOCUS, .Border=EDGE,
		.Danger=DANGER, .Success=PLAY, .Scrollbar_Track=PAPER, .Scrollbar_Thumb=THUMB, .Count=0,
	}) {
		if role != .Count { theme.colors[int(role)] = ui.rgb(hex) }
	}
	theme.colors[int(alicorn.Style_Color_Role.Selection)] = ui.Color{1, 0.42, 0.17, 0.45}

	recipes := &theme.button_recipes.recipes
	danger := recipes[int(alicorn.Button_Variant.Danger)]
	for &recipe in recipes { recipe = base_recipe() }
	recipes[int(alicorn.Button_Variant.Danger)] = danger
	// Words of Alicorn's own buttons, and its tabs.
	for variant in ([2]alicorn.Button_Variant{.Quiet, .Tab}) {
		recipe := &recipes[int(variant)]
		recipe.surface_role, recipe.surface_visible = .Editor_Background, false
	}
	recipes[int(alicorn.Button_Variant.Quiet)].shape.corner_radius = 0
	theme.button_looks = kit_looks[:]

	theme.slider_recipe.track.surface_role = .Border
	theme.slider_recipe.fill.surface_role = .Accent
	theme.slider_recipe.thumb.surface_role = .Text
	theme.slider_recipe.thumb.border_role = .Text
	theme.slider_recipe.focus_indicator_mode = .Keyboard_Only
	// A slider always paints its accessible name. Punks prints its own label,
	// so this one is drawn in the color of the body behind it.
	theme.slider_recipe.label.text_role = .Window_Background
	theme.control_metrics.button = {preferred_height=28, minimum_hit_height=28, content_padding_y=3}
	theme.control_metrics.slider = {preferred_height=28, minimum_hit_height=28, content_padding_y=6}
	theme.control_metrics.text_field = {preferred_height=30, minimum_hit_height=30, content_padding_y=4}
	return theme
}

// list_theme leaves out the ring of the list itself. Its rows cover all of it but
// what shows between them as they move; the rule under the headings says it.
list_theme :: proc() -> alicorn.Style_Theme {
	theme := punks_theme()
	theme.colors[int(alicorn.Style_Color_Role.Focus)] = ui.rgb(PAPER)
	return theme
}

// lens_theme has sliders that rest in the middle, so none of the track is filled.
lens_theme :: proc() -> alicorn.Style_Theme {
	theme := punks_theme()
	theme.slider_recipe.fill = theme.slider_recipe.track
	// The color its hidden name is drawn in: the paper of the list.
	theme.colors[int(alicorn.Style_Color_Role.Window_Background)] = ui.rgb(PAPER)
	return theme
}

// Alicorn has no transport icons, so Punks draws its own set, all from one
// grid: rasterized at twice their size and smoothed by sampling.
glyph_image :: proc(rt: ^alicorn.Runtime, glyph: Glyph, hex: u32) -> alicorn.Image_Handle {
	SIDE :: GLYPH_SIZE*2
	inside :: proc(glyph: Glyph, x, y: f32) -> bool {
		// x and y run from 0 to 1; a right-pointing triangle between two edges.
		triangle :: proc(x, y, left, right: f32) -> bool {
			return x >= left && x <= right && abs(y-0.5) <= 0.42*(right-x)/(right-left)
		}
		tall := y >= 0.08 && y <= 0.92
		switch glyph {
		case .Play: return triangle(x, y, 0.16, 0.92)
		case .Pause: return tall && ((x >= 0.16 && x <= 0.40) || (x >= 0.60 && x <= 0.84))
		case .Stop: return x >= 0.14 && x <= 0.86 && y >= 0.14 && y <= 0.86
		case .Next: return triangle(x, y, 0.08, 0.76) || (tall && x >= 0.76 && x <= 0.92)
		case .Previous: return triangle(1-x, y, 0.08, 0.76) || (tall && x >= 0.08 && x <= 0.24)
		case .Back, .Forward:
			side := x if glyph == .Forward else 1-x
			return abs(y-0.5) <= 0.40 && abs(side-(0.72-abs(y-0.5))) <= 0.10
		case .Star, .Star_Outline:
			// How far out the edge of a five-pointed star is in this direction.
			dx, dy := x-0.5, y-0.54
			turn := f32(math.TAU/5)
			angle := math.mod(math.atan2(dx, -dy)+math.TAU+turn/2, turn)-turn/2
			outer, inner := f32(0.50), f32(0.21)
			tip := [2]f32{0, outer}
			notch := [2]f32{math.sin(turn/2)*inner, math.cos(turn/2)*inner}
			distance := math.sqrt(dx*dx+dy*dy)
			at := [2]f32{math.sin(abs(angle)), math.cos(abs(angle))}
			edge := notch-tip
			reach := (tip.x*edge.y-tip.y*edge.x)/(at.x*edge.y-at.y*edge.x)
			if glyph == .Star { return distance <= reach }
			return distance <= reach && distance >= reach*0.70
		case .Loop:
			// A round trip: a ring open at the upper right, with a head there.
			dx, dy := x-0.48, y-0.54
			distance := math.sqrt(dx*dx+dy*dy)
			open := dx > 0 && dy < 0 && dx > -dy*0.25
			if distance >= 0.29 && distance <= 0.42 && !open { return true }
			return x >= 0.52 && x <= 0.86 && abs(y-0.185) <= 0.19*(0.86-x)/0.34
		case .Similar:
			// Two waveforms alike, one behind the other.
			for bar in ([5][2]f32{{0.12, 0.16}, {0.31, 0.42}, {0.50, 0.30}, {0.69, 0.42}, {0.88, 0.16}}) {
				if abs(x-bar[0]) <= 0.055 && abs(y-0.5) <= bar[1] { return true }
			}
			return false
		case .Pin, .Pinned:
			// A pushpin leaning to the right: head, neck, collar and needle.
			across, along := (x-0.5+y-0.5)*0.7071, (y-0.5-x+0.5)*0.7071
			across = abs(across)
			if along >= -0.50 && along <= -0.38 { return across <= 0.25 }
			if along > -0.38 && along < 0 { return across <= 0.17 && (glyph == .Pinned || across >= 0.08) }
			if along >= 0 && along <= 0.11 { return across <= 0.31 }
			return along > 0.11 && along <= 0.54 && across <= 0.045
		case .Gear:
			dx, dy := x-0.5, y-0.5
			distance := math.sqrt(dx*dx+dy*dy)
			if distance <= 0.115 { return true }
			if distance >= 0.25 && distance <= 0.36 { return true }
			return distance > 0.36 && distance <= 0.49 && math.cos(8*math.atan2(dy, dx)) > 0.15
		case .Down: return abs(x-0.5) <= 0.40 && abs(y-(0.72-abs(x-0.5))) <= 0.10
		case .Up: return (y >= 0.10 && y <= 0.52 && abs(x-0.5) <= y-0.10) || (abs(x-0.5) <= 0.10 && y >= 0.50 && y <= 0.90)
		}
		return false
	}
	pixels := alicorn.Image_Decoded{
		rgba8=make([]u8, SIDE*SIDE*4), width=SIDE, height=SIDE, allocator=context.allocator,
	}
	defer alicorn.image_decoded_destroy(&pixels)
	for y in 0..<SIDE {
		for x in 0..<SIDE {
			covered := 0
			for sample in 0..<16 {
				sx := (f32(x)+(f32(sample%4)+0.5)/4)/SIDE
				sy := (f32(y)+(f32(sample/4)+0.5)/4)/SIDE
				if inside(glyph, sx, sy) { covered += 1 }
			}
			at := (y*SIDE+x)*4
			pixels.rgba8[at], pixels.rgba8[at+1], pixels.rgba8[at+2] = u8(hex>>16), u8(hex>>8), u8(hex)
			pixels.rgba8[at+3] = u8(covered*255/16)
		}
	}
	handle, _ := alicorn.image_adopt_decoded(rt, &pixels)
	return handle
}

// A group is one control made of quiet keys: one outline around them all.
GROUP_PADDING :: 2
// The theme gives no button less than this, scaled with the text.
GROUP_KEY_HEIGHT :: 28

group_width :: proc(count: int, key_width: f32) -> f32 { return f32(count)*key_width+2*GROUP_PADDING }

// rule is a full-width line between areas of the face.
rule :: proc(ctx: ^ui.UI, key: string, color: u32 = RULE, thickness: f32 = 1) {
	if ui.panel(ctx, key=key, height=thickness, fill=ui.rgb(color), label=key) {}
}

// badge is the A or B marker of a comparison.
badge :: proc(ctx: ^ui.UI, letter, key: string, color: u32, scale: f32) {
	if ui.panel(ctx, key=key, width=18*scale, height=18*scale, radius=2, fill=ui.rgb(color),
		align=.Center, justify=.Center, label=key) {
		_ = say(ctx, .Figure, letter, "badge-letter", weight=700, color=ON_PLAY)
	}
}

text_scale :: proc(rt: ^alicorn.Runtime) -> f32 {
	observation := alicorn.style_root_accessibility_observation_get(rt)
	if !observation.text_scale_known { return 1 }
	return max(1, observation.text_scale)
}
