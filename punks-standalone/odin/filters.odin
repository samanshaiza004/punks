package main

import "core:fmt"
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
	if key_button(app, ctx, "Filters", "filters", 72*text_scale(ctx.runtime), height,
		{label="Filters", held=filtering(app), tip=tip}) {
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
			return key_button(app, ctx, fmt.tprintf("Remove the filter %s", what), what, text_width(ctx.runtime, label, SIZE_CONTROL*scale, 600)+18,
				GROUP_KEY_HEIGHT*scale, {label=label, tip="Drop this filter"})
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
	if labels { _ = panel_label(ctx, "LENGTH", "filter-length-label") }
	key_width := min(FILTER_LENGTH_WIDTH*scale, (width-32)/len(length_choices))
	if ui.panel(ctx, key="filter-lengths-group", width=group_width(len(length_choices), key_width),
		height=GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING, padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=CLEAR) {
		if ui.row(ctx, key="filter-lengths", height=GROUP_KEY_HEIGHT*scale) {
			for choice in length_choices {
				held := choice.min == filter.min_seconds && choice.max == filter.max_seconds
				if key_button(app, ctx, choice.label if choice.max+choice.min > 0 else "Any length", choice.label, key_width, GROUP_KEY_HEIGHT*scale,
					{label=choice.label, held=held, radio=true, quiet=true}) && !held {
					filter_send(app, ctx, filter.kinds, choice.min, choice.max)
				}
			}
		}
	}
}

// Any number of kinds can be kept. With none chosen, all of them are.
filter_kinds :: proc(app: ^App, ctx: ^ui.UI, scale, width: f32, labels: bool) {
	filter := app.state.filter
	count := len(filter.available)
	if count == 0 { return }
	if labels { _ = panel_label(ctx, "TYPE", "filter-kind-label") }
	key_width := min(FILTER_KIND_WIDTH*scale, (width-32-(72*scale if filtering(app) else 0))/f32(count))
	if ui.panel(ctx, key="filter-kinds-group", width=group_width(count, key_width),
		height=GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING, padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=CLEAR) {
		if ui.row(ctx, key="filter-kinds", height=GROUP_KEY_HEIGHT*scale) {
			for kind in filter.available {
				others := make([dynamic]string, 0, count, context.temp_allocator)
				held := false
				for chosen in filter.kinds {
					if chosen == kind { held = true } else { append(&others, chosen) }
				}
				if key_button(app, ctx, kind, kind, key_width, GROUP_KEY_HEIGHT*scale,
					{label=kind, held=held, toggle=true, quiet=true}) {
					if !held { append(&others, kind) }
					filter_send(app, ctx, others[:], filter.min_seconds, filter.max_seconds)
				}
			}
		}
	}
}

filter_clear :: proc(app: ^App, ctx: ^ui.UI, scale: f32) {
	if !filtering(app) { return }
	if key_button(app, ctx, "Clear", "filters-clear", 58*scale, GROUP_KEY_HEIGHT*scale, {label="Clear", quiet=true, tip="Show every sound again"}) {
		filter_send(app, ctx, nil, 0, 0)
	}
}
