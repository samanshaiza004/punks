package main

import "core:fmt"
import "core:slice"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// Length_Choice is one range of lengths to keep, in seconds.
Length_Choice :: struct {
	label: string,
	min, max: f64,
}

@(rodata)
length_choices := [4]Length_Choice{
	{"Any", 0, 0},
	{"Under 1 s", 0, 1},
	{"1 to 5 s", 1, 5},
	{"Over 5 s", 5, 0},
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
	width := main_width(app)
	labels := width >= 420*scale
	needed := group_width(len(length_choices), FILTER_LENGTH_WIDTH*scale)+
		group_width(max(1, len(app.state.filter.available)), FILTER_KIND_WIDTH*scale)+230*scale
	line := GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING
	if width >= needed {
		if ui.row(ctx, key="filters-row", height=line+12, gap=10, align=.Center, clip=true, label="Filters") {
			toolbar_inset(ctx, "filters-start")
			filter_lengths(app, ctx, scale, width, labels)
			filter_kinds(app, ctx, scale, width, labels)
			filter_clear(app, ctx, scale)
		}
	} else {
		if ui.column(ctx, key="filters-rows", height=2*line+20, gap=8, justify=.Center, clip=true, label="Filters") {
			if ui.row(ctx, key="filters-row-lengths", height=line, gap=10, align=.Center, clip=true) {
				toolbar_inset(ctx, "filters-start")
				filter_lengths(app, ctx, scale, width, labels)
			}
			if ui.row(ctx, key="filters-row-kinds", height=line, gap=10, align=.Center, clip=true) {
				toolbar_inset(ctx, "filters-kinds-start")
				filter_kinds(app, ctx, scale, width, labels)
				filter_clear(app, ctx, scale)
			}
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
	if ui.row(ctx, key="filter-chips", height=(GROUP_KEY_HEIGHT+8)*scale, gap=8, align=.Center, clip=true, label="Filters in use") {
		toolbar_inset(ctx, "filter-chips-start")
		chip :: proc(app: ^App, ctx: ^ui.UI, what: string, scale: f32) -> bool {
			label := fmt.tprintf("%s  ×", what)
			return key_button(app, ctx, fmt.tprintf("Remove the filter %s", what), what, text_width(ctx.runtime, label, SIZE_CONTROL*scale, 600)+18, GROUP_KEY_HEIGHT*scale, {label=label, tip="Drop this filter"})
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
	rule(ctx, "filters-rule")
}

filter_lengths :: proc(app: ^App, ctx: ^ui.UI, scale, width: f32, labels: bool) {
	filter := app.state.filter
	if labels { _ = say(ctx, .Heading, "LENGTH", "filter-length-label") }
	key_width := min(FILTER_LENGTH_WIDTH*scale, (width-32)/len(length_choices))
	keys: [len(length_choices)]Segment
	for choice, i in length_choices {
		keys[i] = {label=choice.label, name="" if choice.max+choice.min > 0 else "Any length",
			held=choice.min == filter.min_seconds && choice.max == filter.max_seconds}
	}
	if pressed, _, ok := segments(app, ctx, "filter-lengths-group", keys[:], key_width, GROUP_KEY_HEIGHT*scale, .Choice); ok {
		filter_send(app, ctx, filter.kinds, length_choices[pressed].min, length_choices[pressed].max)
	}
}

// Any number of kinds can be kept. With none chosen, all of them are.
filter_kinds :: proc(app: ^App, ctx: ^ui.UI, scale, width: f32, labels: bool) {
	filter := app.state.filter
	count := len(filter.available)
	if count == 0 { return }
	if labels { _ = say(ctx, .Heading, "TYPE", "filter-kind-label") }
	key_width := min(FILTER_KIND_WIDTH*scale, (width-32-(72*scale if filtering(app) else 0))/f32(count))
	keys := make([]Segment, count, context.temp_allocator)
	for kind, i in filter.available { keys[i] = {label=kind, held=slice.contains(filter.kinds, kind)} }
	if pressed, _, ok := segments(app, ctx, "filter-kinds-group", keys, key_width, GROUP_KEY_HEIGHT*scale, .Switch); ok {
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
