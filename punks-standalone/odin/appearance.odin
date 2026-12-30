package main

import "core:math"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// The look of a recorder at night: near-black surfaces, off-white ink, mint for
// recorded sound, and one orange for what is chosen or playing.

BODY    :: u32(0x141517)
PAPER   :: u32(0x0C0D0E) // the list and the waveform wells
KEY     :: u32(0x202224)
INK     :: u32(0xECEBE6)
INK_2   :: u32(0xA6A8AA)
INK_OFF :: u32(0x5E6165) // disabled only
EDGE    :: u32(0x73777C) // boundaries of controls
RULE    :: u32(0x2C2F32) // dividers, which carry no information
THUMB   :: u32(0x73777C)
PLAY    :: u32(0xFF6A2B) // chosen, playing, and the playhead
ON_PLAY :: u32(0x160803) // ink on that
WAVE    :: u32(0x9FFFC0) // recorded sound
REF     :: INK           // reference A
CAND    :: PLAY          // candidate B
CHOSEN  :: u32(0x2E1E16) // the chosen row, a warm shade of the list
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

Glyph :: enum { Previous, Play, Pause, Stop, Next, Up, Back, Forward, Star, Star_Outline, Loop, Similar, Pin, Pinned, Gear }
Glyph_Ink :: enum { Ink, Quiet, Off, On_Play, Play }
GLYPH_SIZE :: 14

punks_styles_ensure :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.theme != 0 { return }
	app.theme = alicorn.style_theme_register(rt, punks_theme())
	app.row_theme = alicorn.style_theme_register(rt, row_theme())
	app.list_theme = alicorn.style_theme_register(rt, list_theme())
	for glyph in Glyph {
		for color, ink in ([Glyph_Ink]u32{.Ink=INK, .Quiet=INK_2, .Off=INK_OFF, .On_Play=ON_PLAY, .Play=PLAY}) {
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

	ease :: proc(ms: int) -> alicorn.Button_Property_Transitions {
		return {surface={duration=time.Duration(ms)*time.Millisecond, easing=.Ease}}
	}
	for &recipe, variant in theme.button_recipes.recipes {
		if alicorn.Button_Variant(variant) == .Danger || alicorn.Button_Variant(variant) == .Count { continue }
		recipe = alicorn.Button_Recipe{
			defined=true,
			shape={kind=.Rounded_Rectangle, corner_radius=KEY_RADIUS},
			surface_role=.Surface, text_role=.Text, surface_visible=true,
			// Hover and press only shade, so a selected row stays orange
			// under the pointer.
			selected={surface_role=.Accent, surface_mix=1, text_role=.Accent_Text, text_mix=1},
			hovered={surface_role=.Text, surface_mix=0.11},
			pressed={surface_role=.Text, surface_mix=0.18},
			disabled={text_role=.Muted_Text, text_mix=1},
			focus_indicator_mode=.Keyboard_Only,
			focus_role=.Focus, semantic_active_role=.Semantic_Focus,
			state_transitions={hovered=ease(80), pressed=ease(60)},
		}
		#partial switch alicorn.Button_Variant(variant) {
		case .Default: // a quiet key, which stands on the body
			recipe.surface_role = .Subtle_Surface
		case .Primary: // a lit key
			recipe.surface_role, recipe.text_role = .Accent, .Accent_Text
		case .Toolbar: // a row of the results, solid because rows pass over each other
			recipe.surface_role = .Editor_Background
			recipe.shape.corner_radius = 0
		case .Quiet:
			recipe.surface_role, recipe.surface_visible = .Editor_Background, false
			recipe.shape.corner_radius = 0
		case .Tab:
			recipe.surface_role, recipe.surface_visible = .Editor_Background, false
		}
	}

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

// row_theme is for the rows of the results. A chosen row is a warm shade with a
// bright name and an orange edge, so that solid orange is left for what plays,
// the open tab and the main action, and a waveform keeps its color.
row_theme :: proc() -> alicorn.Style_Theme {
	theme := punks_theme()
	theme.colors[int(alicorn.Style_Color_Role.Accent)] = ui.rgb(CHOSEN)
	theme.colors[int(alicorn.Style_Color_Role.Accent_Text)] = ui.rgb(FOCUS)
	return theme
}

// list_theme leaves out the ring of the list itself. Its rows cover all of it but
// what shows between them as they move; the rule under the headings says it.
list_theme :: proc() -> alicorn.Style_Theme {
	theme := punks_theme()
	theme.colors[int(alicorn.Style_Color_Role.Focus)] = ui.rgb(PAPER)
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

// A key is a flat physical button: an outline with a heavier bottom edge, and a
// drawn symbol or a short word. name is its accessible name.
Key_Face :: struct {
	// Both together put the symbol before the word.
	glyph: Maybe(Glyph),
	label: string,
	// Lit and held keys are filled with the play color.
	lit, held, disabled: bool,
	// One of a set, such as the parts of a sound search.
	radio: bool,
	// On or off by itself, such as a kind of file to keep.
	toggle: bool,
	// A secondary action: a word or symbol without the key around it.
	quiet: bool,
	// A symbol alone, which takes the play color itself when held and is
	// subdued otherwise.
	bare: bool,
	tip: string,
}

key_button :: proc(app: ^App, ctx: ^ui.UI, name, key: string, width, height: f32, face: Key_Face) -> bool {
	variant := alicorn.Button_Variant.Toolbar
	if face.lit { variant = .Primary }
	// A quiet key rests in the color of the body and shades like any key.
	if face.quiet && (face.bare || !face.held) { variant = .Default }
	id, activated := alicorn.button_begin(ctx, "", key=alicorn.key_string(key),
		style=ui.layout_style(.Column, width=width, height=height),
		state=alicorn.Button_State{disabled=face.disabled, selected=face.held && !face.bare},
		content_style=alicorn.button_content_style(.Center, .Center, padding_x=0, padding_y=0),
		variant=variant)
	if id == 0 { return false }
	states: alicorn.Semantic_States
	actions: alicorn.Semantic_Actions
	if face.disabled {
		states = alicorn.semantic_states_add(states, .Disabled)
	} else {
		actions = alicorn.semantic_actions_add(actions, .Press)
	}
	role := alicorn.Semantic_Role.Button
	if face.radio {
		// Checked, not Selected: Alicorn keeps a selected element in the
		// accessibility tree after its node is gone.
		role = .Radio_Button
		if face.held { states = alicorn.semantic_states_add(states, .Checked) }
	} else if face.toggle {
		role = .Checkbox
		if face.held { states = alicorn.semantic_states_add(states, .Checked) }
	}
	_ = alicorn.semantic_description(ctx, role, name, states=states, actions=actions)
	// Before the children: a tooltip belongs to the node just described.
	if len(face.tip) > 0 { _ = alicorn.tooltip(ctx, face.tip) }

	inverted := (face.lit || face.held) && !face.bare
	edge := ui.rgb(EDGE)
	if face.disabled { edge = ui.rgb(RULE) }
	if inverted { edge = ui.rgb(PLAY) }
	lip := edge
	outline := ui.border(1, edge)
	// The outline would cover the focus ring the button paints beneath it.
	if face.quiet || (alicorn.focused_node(ctx.runtime) == id && ctx.runtime.focus_visible) { outline, lip = {}, CLEAR }
	if ui.panel(ctx, key="key-face", width=width, height=height, radius=KEY_RADIUS,
		stroke=outline, fill=CLEAR, align=.Center, justify=.Center, label="key-face") {
		if ui.row(ctx, key="key-mark", height=max(0, height-3), gap=6, align=.Center, justify=.Center) {
			glyph, drawn := face.glyph.?
			if drawn {
				ink := Glyph_Ink.Ink
				if face.bare { ink = .Play if face.held else .Quiet }
				if face.disabled { ink = .Off }
				if inverted { ink = .On_Play }
				size := f32(17 if face.bare else GLYPH_SIZE)
				_ = alicorn.image(ctx, app.glyphs[glyph][ink], key=alicorn.key_string("key-glyph"),
					style=ui.layout_style(width=size, height=size))
			}
			if len(face.label) > 0 {
				color := ui.rgb(INK)
				if face.disabled { color = ui.rgb(INK_OFF) }
				if inverted { color = ui.rgb(ON_PLAY) }
				_ = ui.text(ctx, face.label, key="key-label", size=SIZE_CONTROL, color=color,
					decorative=true, text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=600})
			}
		}
		if ui.panel(ctx, key="key-lip", width=max(0, width-4), height=2, fill=lip, label="key-lip") {}
	}
	alicorn.button_end(ctx)
	return activated && !face.disabled
}

// A group is one control made of quiet keys: one outline around them all.
GROUP_PADDING :: 2
// The theme gives no button less than this, scaled with the text.
GROUP_KEY_HEIGHT :: 28

group_width :: proc(count: int, key_width: f32) -> f32 { return f32(count)*key_width+2*GROUP_PADDING }

group_outline :: proc() -> ui.Border { return ui.border(1, ui.rgb(EDGE)) }

// rule is a full-width line between areas of the face.
rule :: proc(ctx: ^ui.UI, key: string, color: u32 = RULE, thickness: f32 = 1) {
	if ui.panel(ctx, key=key, height=thickness, fill=ui.rgb(color), label=key) {}
}

// label names a part of the face, as printed on a panel.
panel_label :: proc(ctx: ^ui.UI, text, key: string, style := alicorn.DEFAULT_STYLE) -> alicorn.Node_ID {
	return ui.text(ctx, text, key=key, size=SIZE_LABEL, style=style, font=.Monospace,
		text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700}, color=ui.rgb(INK_2))
}

// badge is the A or B marker of a comparison.
badge :: proc(ctx: ^ui.UI, letter, key: string, color: u32, scale: f32) {
	if ui.panel(ctx, key=key, width=18*scale, height=18*scale, radius=2, fill=ui.rgb(color),
		align=.Center, justify=.Center, label=key) {
		_ = ui.text(ctx, letter, key="badge-letter", size=SIZE_META, font=.Monospace,
			color=ui.rgb(ON_PLAY), text_style=alicorn.Text_Style{font_weight=700})
	}
}

text_scale :: proc(rt: ^alicorn.Runtime) -> f32 {
	observation := alicorn.style_root_accessibility_observation_get(rt)
	if !observation.text_scale_known { return 1 }
	return max(1, observation.text_scale)
}
