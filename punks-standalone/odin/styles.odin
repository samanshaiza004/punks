package main

import alicorn "alicorn:runtime"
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

Voice_Look :: struct {
	size, weight: f32,
	font: alicorn.Font_Role,
	color: u32,
	slant: alicorn.Text_Slant,
}

voices := [Voice]Voice_Look{
	.Brand   = {SIZE_IDENTITY, 800, .UI, INK, .Italic},
	.Title   = {SIZE_NAME, 700, .UI, INK, .Upright},
	.Strong  = {SIZE_CONTROL, 700, .UI, INK, .Upright},
	.Row     = {SIZE_ROW, 400, .UI, INK, .Upright},
	.Body    = {SIZE_CONTROL, 400, .UI, INK, .Upright},
	.Note    = {SIZE_META, 400, .UI, INK_2, .Upright},
	.Figure  = {SIZE_META, 400, .Monospace, INK_2, .Upright},
	.Tick    = {SIZE_LABEL, 400, .Monospace, INK_2, .Upright},
	.Heading = {SIZE_LABEL, 700, .Monospace, INK_2, .Upright},
}

// say writes a text in one of the voices, on one line that ends in an ellipsis
// where it has no room unless it wraps. Zero color, size and weight are the voice's.
say :: proc(ctx: ^ui.UI, voice: Voice, text, key: string, width: f32 = -1, height: f32 = -1, grow: f32 = 0,
	color: u32 = 0, size: f32 = 0, weight: f32 = 0, wraps := false, decorative := false) -> alicorn.Node_ID {
	look := voices[voice]
	if color != 0 { look.color = color }
	if size != 0 { look.size = size }
	if weight != 0 { look.weight = weight }
	return ui.text(ctx, text, key=key, size=look.size, font=look.font, color=ui.rgb(look.color), decorative=decorative,
		style=ui.layout_style(width=width, height=height, grow=grow),
		text_style=alicorn.Text_Style{overflow=.Wrap if wraps else .Ellipsis, font_weight=look.weight, slant=look.slant})
}

// space keeps a gap that a row or column does not give by itself.
space :: proc(ctx: ^ui.UI, key: string, width: f32 = -1, height: f32 = -1, grow: f32 = 0) {
	_ = ui.text(ctx, "", key=key, style=ui.layout_style(width=width, height=height, grow=grow))
}

// The looks of what can be pressed. Alicorn mixes the states of each: hover,
// press, chosen, disabled and focus are in punks_theme and nowhere else.
SOLID  :: alicorn.Button_Variant.Custom_1 // a key with an outline
LIT    :: alicorn.Button_Variant.Custom_2 // the main action, in the play color
SOFT   :: alicorn.Button_Variant.Custom_3 // a key on the body, without an outline
MARK   :: alicorn.Button_Variant.Custom_4 // a symbol alone; its own color says on
ROW    :: alicorn.Button_Variant.Custom_5 // a row of the results
LINK   :: alicorn.Button_Variant.Custom_6 // a row or word that leads somewhere
AWAY_A :: alicorn.Button_Variant.Custom_7 // the way to A, at the edge of the map
AWAY_B :: alicorn.Button_Variant.Custom_8 // and to B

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
		style=ui.layout_style(.Column, width=width, height=height), state=state, variant=look,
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
	if look == MARK { ink = .Play if face.held else .Quiet } else if look == LIT || face.held { ink = .On_Play }
	if face.disabled { ink = .Off }
	if ui.row(ctx, key="key-mark", height=max(0, height-2), gap=6, align=.Center, justify=.Center) {
		if glyph, drawn := face.glyph.?; drawn {
			size := f32(17 if look == MARK else GLYPH_SIZE)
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
segments :: proc(app: ^App, ctx: ^ui.UI, key: string, keys: []Segment, key_width, key_height: f32, kind: Key_Kind, fill := CLEAR,
	again := false) -> (pressed: int, group: alicorn.Node_ID, ok: bool) {
	total := group_width(len(keys), key_width)
	for s in keys { if s.width > 0 { total += s.width-key_width } }
	if ui.panel(ctx, key=key, width=total, height=key_height+2*GROUP_PADDING, padding=GROUP_PADDING,
		radius=KEY_RADIUS, stroke=ui.border(1, ui.rgb(EDGE)), fill=fill, label=key) {
		group = ui.current_container(ctx)
		if ui.row(ctx, key="group-keys", height=key_height, clip=true) {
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
	id, pressed = alicorn.button_begin(ctx, "", key=alicorn.key_string(key), variant=LINK,
		style=ui.layout_style(.Column if stacked else .Row, width=-1, height=height, gap=2 if stacked else 12, align=.Stretch if stacked else .Center, clip=true),
		content_style=alicorn.button_content_style(.Start, .Center, padding_x=0, padding_y=0))
	if id == 0 { return }
	_ = alicorn.semantic_description(ctx, .Button, name, description=about, actions=alicorn.semantic_actions_add({}, .Press))
	_ = alicorn.tooltip(ctx, tip)
	return true, pressed
}
