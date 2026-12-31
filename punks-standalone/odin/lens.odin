package main

import "core:fmt"
import "core:math"
import "core:strings"
import alicorn "alicorn:runtime"
import nf "alicorn:kit/number_field"
import ui "alicorn:ui"

// A lens says what the person would rather have of the matches: brighter, with a
// shorter tail, and by how much. The list is over it the whole time, so that each
// step shows what it does. The backend orders them; see the command "lens".

// Lens has its leans in the order of Quality, from -1 to 1. See punks_core::Lens.
Lens :: struct {
	brightness, attack, tail, length, noise, hits: f32,
	longest_ms: f64, // 0 for any length
}

Quality :: enum { Brightness, Attack, Tail, Length, Noise, Hits }

Quality_Words :: struct { less, more, tip: string }

quality_words := [Quality]Quality_Words{
	.Brightness = {"Darker", "Brighter", "the middle of its power across frequency"},
	.Attack = {"Sharper", "Softer", "how fast it starts"},
	.Tail = {"Short tail", "Long tail", "how long it takes to fall by 20 dB"},
	.Length = {"Shorter", "Longer", "how long it sounds"},
	.Noise = {"Tonal", "Noisy", "from a tone to noise"},
	.Hits = {"One hit", "Many hits", "how many times it starts"},
}

// lean_words end a sentence with what a sound is more of than others.
lean_words := [Quality][2]string{
	.Brightness = {"darker", "brighter"}, .Attack = {"sharper", "softer"}, .Tail = {"shorter in its tail", "longer in its tail"},
	.Length = {"shorter", "longer"}, .Noise = {"more tonal", "noisier"}, .Hits = {"simpler", "busier"},
}

// Lens_View is what was asked for last. While the backend is at work on one lens, a
// drag may be many further; only the latest of them is sent then.
Lens_View :: struct {
	open: bool,
	asked: Lens,
	request: u64,
	waiting: bool,
	longest: nf.State,
}

// The longest sound that is searched by.
LENS_LONGEST_MS :: 4000

lens_leans :: proc(lens: ^Lens) -> [Quality]^f32 {
	return {.Brightness=&lens.brightness, .Attack=&lens.attack, .Tail=&lens.tail, .Length=&lens.length, .Noise=&lens.noise, .Hits=&lens.hits}
}

lens_busy :: proc(app: ^App) -> bool { return app.lens.request > app.state.last_request_id }

// lens_now is the lens as the person has it, ahead of the list by a moment.
lens_now :: proc(app: ^App) -> Lens {
	return app.lens.asked if app.lens.waiting || lens_busy(app) else app.state.similar.lens
}

lens_leaning :: proc(lens: Lens) -> bool {
	lens := lens
	for lean in lens_leans(&lens) { if lean^ != 0 { return true } }
	return false
}

lens_ask :: proc(app: ^App, lens: Lens) {
	app.lens.asked, app.lens.waiting = lens, true
	lens_follow(app)
}

// lens_follow sends what was asked for once the backend is done with the last.
lens_follow :: proc(app: ^App) {
	if !app.lens.waiting || lens_busy(app) { return }
	app.next_diagnostic_request_id += 1
	app.lens.waiting, app.lens.request = false, app.next_diagnostic_request_id
	send(app, Command{op="lens", lens=app.lens.asked, request_id=app.lens.request})
}

lens_same_direction :: proc(a, b: Lens) -> bool {
	a, b := a, b
	first, second := lens_leans(&a), lens_leans(&b)
	for lean, q in first { if math.sign(lean^) != math.sign(second[q]^) { return false } }
	return a.longest_ms == b.longest_ms
}

// lens_name says a lens in words, the strongest lean first.
lens_name :: proc(lens: Lens) -> string {
	lens := lens
	leans := lens_leans(&lens)
	words := make([dynamic]string, 0, len(Quality)+1, context.temp_allocator)
	said: bit_set[Quality]
	for _ in Quality {
		top: f32
		best: Quality
		for lean, q in leans { if q not_in said && abs(lean^) > top { top, best = abs(lean^), q } }
		if top == 0 { break }
		said += {best}
		word := quality_words[best].more if leans[best]^ > 0 else quality_words[best].less
		append(&words, word if len(words) == 0 else strings.to_lower(word, context.temp_allocator))
	}
	if lens.longest_ms > 0 { append(&words, fmt.tprintf("%s %s", "At most" if len(words) == 0 else "at most", format_ms(lens.longest_ms))) }
	return strings.join(words[:], ", ", context.temp_allocator)
}

// standing_text says how a sound compares with the other matches in one quality.
standing_text :: proc(standing: f32, q: Quality) -> string {
	if standing >= 0.5 { return fmt.tprintf("%s than %.0f%%", lean_words[q][1], 100*standing) }
	return fmt.tprintf("%s than %.0f%%", lean_words[q][0], 100*(1-standing))
}

// lens_reason is why a match is where it is, or empty where the lens has no say.
lens_reason :: proc(app: ^App, item: Entry) -> string {
	lens := app.state.similar.lens
	if !app.state.similar.listed || !lens_leaning(lens) { return "" }
	if len(item.standing) != len(Quality) { return "Not measured, so last" }
	parts := make([dynamic]string, 0, len(Quality), context.temp_allocator)
	for lean, q in lens_leans(&lens) { if lean^ != 0 { append(&parts, standing_text(item.standing[int(q)], q)) } }
	text := strings.join(parts[:], ", ", context.temp_allocator)
	return fmt.tprintf("%s%s of the matches", strings.to_upper(text[:1], context.temp_allocator), text[1:])
}

lens_toggle :: proc(app: ^App) {
	if app.state.similar.listed { app.lens.open = !app.lens.open }
}

LENS_KEY_HEIGHT :: 26
LENS_ROW_HEIGHT :: 24
LENS_WORD_WIDTH :: 66
LENS_THUMB :: 8 // the ends of the way of a slider's thumb, from its own

render_lens :: proc(app: ^App, ctx: ^ui.UI) {
	if !app.state.similar.listed { return }
	lens_follow(app)
	scale := text_scale(ctx.runtime)
	key := LENS_KEY_HEIGHT*scale
	line := LENS_ROW_HEIGHT*scale
	head := key+12
	lens := lens_now(app)
	// The list keeps room for a few rows in a low window.
	rows := clamp(int((app.workspace.body-head-key-16-140*scale)/line), 0, len(Quality))
	height := head
	if app.lens.open { height += f32(rows)*line+key+10 }
	if ui.column(ctx, key="lens", height=height, clip=true, label="Lens") {
		if ui.row(ctx, key="lens-row", height=head, padding=6, gap=6, align=.Center, clip=true) {
			space(ctx, "lens-inset", width=0)
			name := lens_name(lens)
			_ = say(ctx, .Note, name if len(name) > 0 else "Closest first", "lens-name", grow=1, color=INK if len(name) > 0 else INK_2)
			_ = alicorn.semantic_description(ctx, .Status, fmt.tprintf("Order: %s", name if len(name) > 0 else "closest first"))
			_ = ui.semantic_live_region(ctx, .Polite)
			if len(name) > 0 { _ = alicorn.tooltip(ctx, name) }
			if key_button(app, ctx, "Lens", "lens-open", 72*scale, key,
				{label="Lens", opens=true, held=app.lens.open, tip="Prefer some of the matches: brighter, shorter, noisier (L)"}, SOFT) {
				lens_toggle(app)
			}
		}
		if app.lens.open {
			for q in Quality { if int(q) < rows { render_lean(app, ctx, q, &lens, line, scale) } }
			render_lens_keys(app, ctx, lens, key, scale)
		}
	}
	rule(ctx, "lens-rule")
}

// render_lean is one quality between its two ends. A mark says where B stands.
render_lean :: proc(app: ^App, ctx: ^ui.UI, q: Quality, lens: ^Lens, height, scale: f32) {
	words := quality_words[q]
	lean := lens_leans(lens)[q]
	if ui.row(ctx, key=fmt.tprintf("lean-%d", int(q)), height=height, padding=0, gap=6, align=.Center, clip=true) {
		space(ctx, "lean-inset", width=4)
		_ = say(ctx, .Note, words.less, "lean-less", width=LENS_WORD_WIDTH*scale, color=INK if lean^ < 0 else INK_2)
		width := max(40, app.workspace.list-2*LENS_WORD_WIDTH*scale-4*6-2*4)
		if ui.row(ctx, key="lean-way", width=width, height=height, align=.Center) {
			theme := alicorn.style_environment_push(ctx, alicorn.Style_Environment{theme=app.lens_theme})
			percent := math.round(lean^*100)
			b := app.state.selected
			tip := fmt.tprintf("By %s", words.tip)
			if len(b.standing) == len(Quality) { tip = fmt.tprintf("B is %s of the matches", standing_text(b.standing[int(q)], q)) }
			if ui.slider_f32(ctx, fmt.tprintf("%s to %s", words.less, strings.to_lower(words.more, context.temp_allocator)), &percent, -100, 100, step=10,
				key=alicorn.key_string("lean-slider"), height=22, width=width) {
				lean^ = percent/100
				lens_ask(app, lens^)
			}
			_ = alicorn.tooltip(ctx, tip)
			alicorn.style_environment_pop(ctx, theme)
			mark :: proc(ctx: ^ui.UI, key: string, at, width, height, tall: f32, color: u32) {
				box := ui.box(ctx, key=key, width=2, height=tall, fill=ui.rgb(color))
				_ = alicorn.position_child(ctx, box, alicorn.positioned(math.round(LENS_THUMB+at*(width-2*LENS_THUMB)-1), height-tall-1))
			}
			mark(ctx, "lean-rest", 0.5, width, height, 3, EDGE)
			if len(b.standing) == len(Quality) { mark(ctx, "lean-b", b.standing[int(q)], width, height, 6, CAND) }
		}
		_ = say(ctx, .Note, words.more, "lean-more", width=LENS_WORD_WIDTH*scale, color=INK if lean^ > 0 else INK_2)
	}
}

render_lens_keys :: proc(app: ^App, ctx: ^ui.UI, lens: Lens, key, scale: f32) {
	lens := lens
	if ui.row(ctx, key="lens-keys", height=key+10, gap=6, align=.Center, clip=true) {
		space(ctx, "lens-keys-inset", width=4)
		_ = say(ctx, .Note, "At most", "lens-longest-label", width=46*scale)
		options := nf.Options{minimum=10, maximum=LENS_LONGEST_MS, step=10, per_unit=10, integer=true, unit="ms",
			format=proc(value: f64, options: nf.Options) -> string {
				if value >= LENS_LONGEST_MS { return "Any" }
				plain := options
				plain.format = nil
				return nf.format_value(value, plain)
			}}
		longest := lens.longest_ms if lens.longest_ms > 0 else LENS_LONGEST_MS
		change := number_key(ctx, &app.lens.longest, "Longest match", "lens-longest", longest, options, 68*scale, key,
			"List only matches that sound no longer than this. Drag, type, or use the arrow keys.")
		if change.kind != .None && change.value != longest {
			lens.longest_ms = 0 if change.value >= LENS_LONGEST_MS else change.value
			lens_ask(app, lens)
		}
		space(ctx, "lens-keys-space", width=0, grow=1)
		if key_button(app, ctx, "No lens", "lens-none", 44*scale, key, {label="None", disabled=lens == {}, tip="List the closest first again"}, SOFT) {
			lens_ask(app, {})
		}
		if key_button(app, ctx, "Kept lenses", "lens-kept", 62*scale, key, {label="Kept", opens=true, tip="Keep this lens, or use one kept before"}, SOFT) {
			node, _ := alicorn.node_by_key(ctx.runtime, alicorn.key_string("lens-kept"), .Button)
			if info, found := alicorn.node_info(ctx.runtime, node); found {
				app.menu_axis = MENU_LENS
				_ = ui.open_context_menu(ui.window_of(ctx), {info.bounds.x, info.bounds.y+info.bounds.h+2}, node)
			}
		}
		space(ctx, "lens-keys-end", width=0)
	}
}

MENU_LENS :: 3 // in app.menu_axis

COMMAND_LENS_KEEP :: alicorn.Action_ID(0x504B0030)
COMMAND_LENS_FORGET :: alicorn.Action_ID(0x504B0031)
COMMAND_LENS_USE :: 0x504B0040 // and those after it

lens_menu :: proc(app: ^App, ctx: ^ui.UI) {
	menu, open := ui.context_menu_begin(ctx, "lens-menu")
	if !open { return }
	lens := lens_now(app)
	kept := false
	for other in app.state.similar.lenses { kept |= lens_same_direction(lens, other) }
	for other, i in app.state.similar.lenses {
		ui.context_menu_item(ctx, alicorn.Action_ID(COMMAND_LENS_USE+i), lens_name(other), enabled=other != lens)
	}
	ui.context_menu_item(ctx, COMMAND_LENS_KEEP, "Keep this lens", enabled=lens != {} )
	if kept { ui.context_menu_item(ctx, COMMAND_LENS_FORGET, "Forget this lens") }
	chosen := ui.context_menu_end(ctx, menu)
	switch chosen {
	case COMMAND_LENS_KEEP, COMMAND_LENS_FORGET:
		send(app, Command{op="keep_lens", lens=lens, after=chosen == COMMAND_LENS_KEEP})
	case:
		i := int(chosen)-COMMAND_LENS_USE
		if i >= 0 && i < len(app.state.similar.lenses) { lens_ask(app, app.state.similar.lenses[i]) }
	}
}
