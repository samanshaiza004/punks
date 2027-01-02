package main

import "core:fmt"
import "core:slice"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Length_Choice is one range of lengths to keep, in seconds.
Length_Choice :: struct {
	label, short: string, // short is for a narrow window with large text
	min, max: f64,
}

@(rodata)
length_choices := [4]Length_Choice{
	{"Any", "Any", 0, 0},
	{"Under 1 s", "< 1 s", 0, 1},
	{"1 to 5 s", "1–5 s", 1, 5},
	{"Over 5 s", "> 5 s", 5, 0},
}

FILTER_LENGTH_WIDTH :: 72
FILTER_KIND_WIDTH :: 48

filtering :: proc(app: ^App) -> bool {
	filter := app.state.filter
	return len(filter.kinds) > 0 || filter.min_seconds > 0 || filter.max_seconds > 0
}

filter_send :: proc(app: ^App, ctx: ^ui.UI, kinds: []string, min_seconds, max_seconds: f64) {
	send(app, Command{op="filter", kinds=kinds, min_seconds=min_seconds, max_seconds=max_seconds})
	_ = alicorn.scroll_region_set_offset(ctx.runtime, app.list_node, 0)
}

// filters_key shows and hides the filters. It stays lit while any is set, so a
// shortened list is never a puzzle.
filters_key :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	if len(app.state.breadcrumbs) == 0 && !app.state.favorites_listed { return }
	tip := "Hide the filters" if app.filters_open else "Show only some lengths or kinds of file"
	if key_button(app, ctx, "Filters", "filters", 72*text_scale(ctx.runtime), height, {label="Filters", held=filtering(app), tip=tip}) {
		app.filters_open = !app.filters_open
	}
}

render_filters :: proc(app: ^App, ctx: ^ui.UI) {
	if app.state.similar.listed { return }
	if !app.filters_open { filter_chips(app, ctx); return }
	if len(app.state.breadcrumbs) == 0 && !app.state.favorites_listed { return }
	scale := text_scale(ctx.runtime)
	labels := main_width(app) >= 420*scale
	if ui.row(ctx, key="filters", height=alicorn.LAYOUT_SIZE_FIT_CONTENT) {
		_ = ui.spacer(ctx, 6)
		if ui.row(ctx, key="filters-row", padding=6, gap=10, grow=1, align=.Center, wrap=true, label="Filters") {
			filter_lengths(app, ctx, scale, labels)
			filter_kinds(app, ctx, scale, labels)
			filter_clear(app, ctx, scale)
		}
	}
	rule(ctx, "filters-rule")
}

// filter_chips says what narrows the list while the bar is closed. A press on
// one drops it.
filter_chips :: proc(app: ^App, ctx: ^ui.UI) {
	if !filtering(app) { return }
	filter := app.state.filter
	scale := text_scale(ctx.runtime)
	if ui.row(ctx, key="filter-chips", height=alicorn.LAYOUT_SIZE_FIT_CONTENT) {
		_ = ui.spacer(ctx, 6)
		if ui.row(ctx, key="filter-chips-row", padding=4, gap=8, grow=1, align=.Center, wrap=true, label="Filters in use") {
			chip :: proc(app: ^App, ctx: ^ui.UI, what: string, scale: f32) -> bool {
				label := fmt.tprintf("%s  ×", what)
				return key_button(app, ctx, fmt.tprintf("Remove the filter %s", what), what, key_word_width(ctx, label)+18, GROUP_KEY_HEIGHT*scale, {label=label, tip="Drop this filter"})
			}
			for choice in length_choices {
				if choice.min+choice.max == 0 || choice.min != filter.min_seconds || choice.max != filter.max_seconds { continue }
				if chip(app, ctx, choice.label, scale) { filter_send(app, ctx, filter.kinds, 0, 0) }
			}
			for kind in filter.kinds {
				if !chip(app, ctx, kind, scale) { continue }
				others := make([dynamic]string, 0, len(filter.kinds), context.temp_allocator)
				for other in filter.kinds { if other != kind { append(&others, other) } }
				filter_send(app, ctx, others[:], filter.min_seconds, filter.max_seconds)
			}
		}
	}
	rule(ctx, "filters-rule")
}

// filter_part keeps a group of keys with the word for it. Close it with ui.row_end.
filter_part :: proc(ctx: ^ui.UI, key, word: string, labels: bool) -> ui.Scope {
	part, _ := ui.row_begin(ctx, key=key, width=alicorn.LAYOUT_SIZE_FIT_CONTENT, gap=10, align=.Center, wrap=true)
	if labels { _ = say(ctx, .Heading, word, key) }
	return part
}

filter_lengths :: proc(app: ^App, ctx: ^ui.UI, scale: f32, labels: bool) {
	filter := app.state.filter
	part := filter_part(ctx, "filter-length-part", "LENGTH", labels)
	defer ui.row_end(ctx, part)
	// All on one line while that is possible: as wide as they like to be, as their
	// words, or as shorter words.
	liked, words := f32(0), f32(0)
	for choice in length_choices {
		fit := key_fit(ctx, choice.label)
		liked += max(FILTER_LENGTH_WIDTH*scale, fit)
		words += fit
	}
	room := main_width(app)-24-2*GROUP_PADDING
	keys: [len(length_choices)]Segment
	for choice, i in length_choices {
		keys[i] = {label=choice.label if words <= room else choice.short, name=choice.label if choice.max+choice.min > 0 else "Any length", key=choice.label,
			held=choice.min == filter.min_seconds && choice.max == filter.max_seconds}
		keys[i].width = key_fit(ctx, keys[i].label)
		if liked <= room { keys[i].width = max(FILTER_LENGTH_WIDTH*scale, keys[i].width) }
	}
	if pressed, _, ok := segments(app, ctx, "filter-lengths-group", keys[:], 0, GROUP_KEY_HEIGHT*scale, .Choice, wraps=true); ok {
		filter_send(app, ctx, filter.kinds, length_choices[pressed].min, length_choices[pressed].max)
	}
}

// Any number of kinds can be kept. With none chosen, all of them are.
filter_kinds :: proc(app: ^App, ctx: ^ui.UI, scale: f32, labels: bool) {
	filter := app.state.filter
	count := len(filter.available)
	if count == 0 { return }
	part := filter_part(ctx, "filter-kind-part", "TYPE", labels)
	defer ui.row_end(ctx, part)
	keys := make([]Segment, count, context.temp_allocator)
	for kind, i in filter.available { keys[i] = {label=kind, held=slice.contains(filter.kinds, kind), width=max(FILTER_KIND_WIDTH*scale, key_fit(ctx, kind))} }
	if pressed, _, ok := segments(app, ctx, "filter-kinds-group", keys, 0, GROUP_KEY_HEIGHT*scale, .Switch, wraps=true); ok {
		kept := make([dynamic]string, 0, count, context.temp_allocator)
		for kind in filter.kinds { if kind != keys[pressed].label { append(&kept, kind) } }
		if !keys[pressed].held { append(&kept, keys[pressed].label) }
		filter_send(app, ctx, kept[:], filter.min_seconds, filter.max_seconds)
	}
}

filter_clear :: proc(app: ^App, ctx: ^ui.UI, scale: f32) {
	if !filtering(app) { return }
	if key_button(app, ctx, "Clear", "filters-clear", 58*scale, GROUP_KEY_HEIGHT*scale, {label="Clear", tip="Show every sound again"}, SOFT) {
		filter_send(app, ctx, nil, 0, 0)
	}
}
