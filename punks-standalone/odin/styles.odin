package main

import "core:time"
import alicorn "alicorn:runtime"
import tree_view "alicorn:kit/tree_view"
import ui "alicorn:ui"

// The vocabulary of the interface: the voices it speaks in and the keys it is
// worked with. Everything here is a table and a procedure. A place that needs
// something else passes it, or calls Alicorn itself.

Voice :: enum {
	Brand,
	Title,   // of the deck and of the settings
	Strong,  // a name that stands for the sound or place at hand
	Row,     // the name of a sound in a list
	Body,
	Note,    // quieter and smaller than what it is about
	Figure,  // a number or path, in the mono face
	Tick,    // a figure along an axis, or a rank
	Heading, // printed on the face
}

voices := [Voice]ui.Text_Look{
	.Brand   = ui.text_look("punks.brand", {size=SIZE_IDENTITY, weight=800, slant=.Italic}),
	.Title   = ui.text_look("punks.title", {size=SIZE_NAME, weight=700}),
	.Strong  = ui.text_look("punks.strong", {size=SIZE_CONTROL, weight=700}),
	.Row     = ui.text_look("punks.name", {size=SIZE_ROW, weight=400}),
	.Body    = ui.text_look("punks.body", {size=SIZE_CONTROL, weight=400}),
	.Note    = ui.text_look("punks.note", {size=SIZE_META, weight=400, color=.Muted_Text}),
	.Figure  = ui.text_look("punks.figure", {size=SIZE_META, weight=400, font=.Monospace, color=.Muted_Text}),
	.Tick    = ui.text_look("punks.tick", {size=SIZE_LABEL, weight=400, font=.Monospace, color=.Muted_Text}),
	.Heading = ui.text_look("punks.heading", {size=SIZE_LABEL, weight=700, font=.Monospace, color=.Muted_Text}),
}

// say writes a text in one of the voices, on one line that ends in an ellipsis
// where it has no room unless it wraps. Zero color, size and weight are the voice's.
say :: proc(ctx: ^ui.UI, voice: Voice, text, key: string, width: f32 = -1, height: f32 = -1, grow: f32 = 0,
	color: u32 = 0, size: f32 = 0, weight: f32 = 0, wraps := false, decorative := false) -> alicorn.Node_ID {
	return ui.text(ctx, text, key=key, look=voices[voice], size=size, color=ui.rgb(color) if color != 0 else ui.DEFAULT_COLOR, decorative=decorative,
		style=ui.layout_style(width=width, height=height, grow=grow),
		text_style={overflow=.Wrap if wraps else .Ellipsis, font_weight=weight})
}

// The width of a word on a key, and of the key around it.
key_word_width :: proc(ctx: ^ui.UI, word: string) -> f32 { return ui.text_width(ctx, word, voices[.Body], text_style={font_weight=600}) }
key_fit :: proc(ctx: ^ui.UI, word: string) -> f32 { return key_word_width(ctx, word)+2*KEY_PADDING }
KEY_PADDING :: 5

// The looks of what can be pressed. Alicorn mixes the states of each: hover,
// press, chosen, disabled and focus are here and nowhere else.
SOLID  := ui.button_look("punks.solid", solid_recipe())            // a key with an outline
LIT    := ui.button_look("punks.lit", lit_recipe())                // the main action, in the play color
SOFT   := ui.button_look("punks.soft", base_recipe())              // a key on the body, without an outline
MARK   := ui.button_look("punks.mark", unlit_recipe())             // a symbol alone; its own color says on
ROW    := ui.button_look("punks.row", row_recipe())                // a row of the results
LINK   := ui.button_look("punks.link", base_recipe())              // a row or word that leads somewhere
AWAY_A := ui.button_look("punks.map.away_a", away_recipe(.Focus))  // the way to A, at the edge of the map
AWAY_B := ui.button_look("punks.map.away_b", away_recipe(.Accent)) // and to B

// How the rows of the folder tree look here. Pressing one goes there, so none stays chosen.
kit_looks := [1]ui.Button_Look_Override{ui.button_override(tree_view.ROW, unlit_recipe())}

// Hover and press only shade, so what is chosen keeps its color under the pointer.
base_recipe :: proc "contextless" () -> ui.Button_Recipe {
	ease :: proc "contextless" (ms: int) -> alicorn.Button_Property_Transitions {
		return {surface={duration=time.Duration(ms)*time.Millisecond, easing=.Ease}}
	}
	return {
		defined=true,
		shape={kind=.Rounded_Rectangle, corner_radius=KEY_RADIUS},
		surface_role=.Subtle_Surface, text_role=.Text, surface_visible=true,
		selected={surface_role=.Accent, surface_mix=1, text_role=.Accent_Text, text_mix=1},
		hovered={surface_role=.Text, surface_mix=0.11},
		pressed={surface_role=.Text, surface_mix=0.18},
		disabled={text_role=.Muted_Text, text_mix=1},
		focus_indicator_mode=.Keyboard_Only,
		focus_role=.Focus, semantic_active_role=.Semantic_Focus,
		state_transitions={hovered=ease(80), pressed=ease(60)},
	}
}

solid_recipe :: proc "contextless" () -> ui.Button_Recipe {
	recipe := base_recipe()
	recipe.surface_role = .Editor_Background
	recipe.outline = {width=1, role=.Border, selected=.Accent, disabled=.Surface}
	return recipe
}

lit_recipe :: proc "contextless" () -> ui.Button_Recipe {
	recipe := base_recipe()
	recipe.surface_role, recipe.text_role = .Accent, .Accent_Text
	return recipe
}

unlit_recipe :: proc "contextless" () -> ui.Button_Recipe {
	recipe := base_recipe()
	recipe.selected = {}
	return recipe
}

row_recipe :: proc "contextless" () -> ui.Button_Recipe {
	recipe := base_recipe()
	// Solid, because rows pass over each other.
	recipe.surface_role = .Editor_Background
	recipe.shape.corner_radius = 0
	recipe.selected = {surface_role=.Accent, surface_mix=0.14, text_role=.Text, text_mix=1}
	// The list around them hides .Focus; see list_theme.
	recipe.focus_role = .Semantic_Focus
	return recipe
}

// Where A and B are when the map does not show them: round, and ringed as they are.
away_recipe :: proc "contextless" (ring: alicorn.Style_Color_Role) -> ui.Button_Recipe {
	recipe := base_recipe()
	recipe.surface_role = .Editor_Background
	recipe.shape.corner_radius = MAP_AWAY
	recipe.outline = {width=2, role=ring}
	recipe.hovered.surface_mix = 0.25
	return recipe
}

// What a key is for a screen reader. A choice is one of a group, a switch is on or
// off by itself.
Key_Kind :: enum { Action, Choice, Switch }

// A key is a flat physical button with a drawn symbol, a short word, or both. name
// is its accessible name.
Key_Face :: struct {
	glyph: Maybe(Glyph),
	label: string,
	tip: string,
	held, disabled: bool,
	opens: bool, // it offers a menu, and says so with a mark behind the word
	kind: Key_Kind,
}

OPENS_SIZE :: 9

key_button :: proc(app: ^App, ctx: ^ui.UI, name, key: string, width, height: f32, face: Key_Face, look := SOLID) -> bool {
	state := alicorn.Button_State{disabled=face.disabled, selected=face.held}
	id, activated := alicorn.button_begin(ctx, "", key=alicorn.key_string(key),
		style=ui.layout_style(.Column, width=width, height=height), state=state, look=look,
		content_style=alicorn.button_content_style(.Center, .Center, padding_x=0, padding_y=0))
	if id == 0 { return false }
	defer alicorn.button_end(ctx)
	role := alicorn.Semantic_Role.Button
	states: alicorn.Semantic_States
	actions := alicorn.semantic_actions_add({}, .Press)
	if face.disabled { states, actions = alicorn.semantic_states_add(states, .Disabled), {} }
	if face.kind != .Action {
		role = .Radio_Button if face.kind == .Choice else .Checkbox
		// Checked, not Selected: Alicorn keeps a selected element in the
		// accessibility tree after its node is gone.
		if face.held { states = alicorn.semantic_states_add(states, .Checked) }
	}
	_ = alicorn.semantic_description(ctx, role, name, states=states, actions=actions)
	// Before the children: a tooltip belongs to the node just described.
	if len(face.tip) > 0 { _ = alicorn.tooltip(ctx, face.tip) }

	ink := Glyph_Ink.Ink
	if look.id == MARK.id { ink = .Play if face.held else .Quiet } else if look.id == LIT.id || face.held { ink = .On_Play }
	if face.disabled { ink = .Off }
	if ui.row(ctx, key="key-mark", height=max(0, height-2), gap=6, align=.Center, justify=.Center) {
		if glyph, drawn := face.glyph.?; drawn {
			size := f32(17 if look.id == MARK.id else GLYPH_SIZE)
			_ = alicorn.image(ctx, app.glyphs[glyph][ink], key=alicorn.key_string("key-glyph"), style=ui.layout_style(width=size, height=size))
		}
		if len(face.label) > 0 { _ = say(ctx, .Body, face.label, "key-label", weight=600, color=glyph_inks[ink], decorative=true) }
		if face.opens { _ = alicorn.image(ctx, app.glyphs[.Down][ink], key=alicorn.key_string("key-opens"), style=ui.layout_style(width=OPENS_SIZE, height=OPENS_SIZE)) }
	}
	return activated && !face.disabled
}

// One key of a group. Its label is its key too, unless key says otherwise.
Segment :: struct {
	label, name, key, tip: string,
	held, disabled: bool,
	width: f32, // in place of the width the keys share
}

// segments is one control made of keys that share an outline. It answers with the
// key that was pressed, but not with a choice that is held already unless again is set.
// One that wraps goes on below where its row has no room.
segments :: proc(app: ^App, ctx: ^ui.UI, key: string, keys: []Segment, key_width, key_height: f32, kind: Key_Kind, fill := ui.NO_PAINT,
	again := false, wraps := false) -> (pressed: int, group: alicorn.Node_ID, ok: bool) {
	total := group_width(len(keys), key_width)
	for s in keys { if s.width > 0 { total += s.width-key_width } }
	fit :: alicorn.LAYOUT_SIZE_FIT_CONTENT
	if ui.panel(ctx, key=key, width=fit if wraps else total, height=fit if wraps else key_height+2*GROUP_PADDING, padding=GROUP_PADDING,
		radius=KEY_RADIUS, stroke=ui.border(1, ui.rgb(EDGE)), fill=fill, label=key) {
		group = ui.current_container(ctx)
		if ui.row(ctx, key="group-keys", height=-1 if wraps else key_height, clip=!wraps, wrap=wraps) {
			for s, i in keys {
				name := s.name if len(s.name) > 0 else s.label
				if key_button(app, ctx, name, s.key if len(s.key) > 0 else s.label, s.width if s.width > 0 else key_width, key_height,
					{label=s.label, tip=s.tip, held=s.held, disabled=s.disabled, kind=kind}, SOFT) && (again || kind != .Choice || !s.held) {
					pressed, ok = i, true
				}
			}
		}
	}
	return
}

// link_begin opens a row that can be pressed. Describe what it shows, then
// alicorn.button_end.
link_begin :: proc(ctx: ^ui.UI, name, key, tip: string, height: f32, stacked := false, about := "") -> (open, pressed: bool) {
	id: alicorn.Node_ID
	id, pressed = alicorn.button_begin(ctx, "", key=alicorn.key_string(key), look=LINK,
		style=ui.layout_style(.Column if stacked else .Row, width=-1, height=height, gap=2 if stacked else 12, align=.Stretch if stacked else .Center, clip=true),
		content_style=alicorn.button_content_style(.Start, .Center, padding_x=0, padding_y=0))
	if id == 0 { return }
	_ = alicorn.semantic_description(ctx, .Button, name, description=about, actions=alicorn.semantic_actions_add({}, .Press))
	_ = alicorn.tooltip(ctx, tip)
	return true, pressed
}
