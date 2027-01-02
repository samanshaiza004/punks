package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

TAB_MAX_WIDTH :: 180

tab_label :: proc(tab: Tab_View) -> string {
	return fmt.tprintf("%s · %s", tab.title, tab.parent) if len(tab.parent) > 0 else tab.title
}

tab_strip_width :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 {
	identity := 104*text_scale(rt)+8 if app.viewport_width >= 520 else 0
	// The New tab, pin and settings keys, the end inset and the gaps between them.
	return min(f32(len(app.state.tabs))*TAB_MAX_WIDTH, f32(app.viewport_width)-identity-3*32-6-6*8)
}

// tabs_shown is the tabs in the order a drop would give while one is dragged, and
// from the drop until the backend has answered it. Alicorn slides them there.
tabs_shown :: proc(app: ^App) -> []Tab_View {
	tabs := make([]Tab_View, len(app.state.tabs), context.temp_allocator)
	copy(tabs, app.state.tabs)
	if !app.tab_drop.dragging && app.tab_drop.request <= app.state.last_request_id { return tabs }
	from, to := -1, -1
	for tab, index in tabs {
		if tab.id == app.tab_drop.source { from = index }
		if tab.id == app.tab_drop.target { to = index+1 if app.tab_drop.after else index }
	}
	if from < 0 || to < 0 { return tabs }
	if from < to { to -= 1 }
	moved := tabs[from]
	if from < to { copy(tabs[from:to], tabs[from+1:to+1]) } else { copy(tabs[to+1:from+1], tabs[to:from]) }
	tabs[to] = moved
	return tabs
}

render_tab_strip :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	tabs := tabs_shown(app)
	items := make([]alicorn.Tab_Bar_Item, len(tabs), allocator=context.temp_allocator)
	for tab, index in tabs {
		items[index] = alicorn.Tab_Bar_Item{
			key=alicorn.key_u64(tab.id),
			label=tab_label(tab),
			tooltip=tab.path if len(tab.path) > 0 else tab.title,
			selected=tab.id == app.state.active_tab,
			closable=len(tabs) > 1,
			semantic_id=alicorn.Semantic_ID{namespace=PUNKS_TAB_SEMANTIC_NAMESPACE, value=tab.id},
		}
	}
	options := alicorn.DEFAULT_TAB_BAR_OPTIONS
	options.min_tab_width = 136
	options.max_tab_width = TAB_MAX_WIDTH
	options.height = TAB_BAR_HEIGHT
	options.close_policy = .Selected_Or_Hover
	options.drag_preview_mode = .Source_Subtree
	options.drag_tracking = alicorn.DRAG_TRACKING_HORIZONTAL_MAGNETIC
	options.presentation = .Compact
	options.gap = 0
	options.appearance = .Connected
	options.layout_continuity = true
	options.selected_fill = ui.rgb(PLAY)
	options.selected_text = ui.rgb(ON_PLAY)
	options.selected_fill_set = true
	options.drag_type = PUNKS_TAB_DRAG_TYPE
	result := alicorn.tab_bar(
		ctx,
		alicorn.key_string("punks-library-tabs"),
		items[:],
		options,
		// As wide as its tabs, so that New tab follows the last one.
		ui.layout_style(.Row, height=TAB_BAR_HEIGHT, width=tab_strip_width(app, rt), clip=true),
	)
	if result.item_index >= 0 && result.item_index < len(tabs) {
		id := tabs[result.item_index].id
		#partial switch result.action {
		case .Select: send(app, Command{op="tab_switch", tab_id=id})
		case .Close: send(app, Command{op="tab_close", tab_id=id})
		}
	}
	if key_button(app, ctx, "New tab", "punks-new-tab", 32, 30, {label="+", tip="New tab"}, SOFT) {
		send(app, Command{op="tab_new"})
	}
}

render_title_row :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	height := title_height(rt)
	if ui.row(ctx, key="application-tabs", height=height, gap=8, align=.End, label="application-tabs") {
		// A narrow window keeps the room for its tabs.
		if app.viewport_width >= 520 {
			if ui.row(ctx, key="identity", width=104*text_scale(rt), height=height, gap=2, align=.Center, clip=true) {
				space(ctx, "identity-inset", width=8)
				_ = say(ctx, .Brand, "punks", "identity-name")
				if ui.column(ctx, key="identity-dot", width=8, height=20, justify=.End) {
					_ = ui.box(ctx, key="identity-lamp", size=7, radius=3.5, fill=ui.rgb(PLAY))
				}
			}
		}
		render_tab_strip(app, rt, ctx)
		space(ctx, "title-end", grow=1)
		render_pin(app, ctx)
		render_settings_gear(app, ctx)
		space(ctx, "title-inset", width=0)
	}
}

// Tab_Drop is where the dragged tab would go: before or after another one.
Tab_Drop :: struct {
	source, target: u64,
	after, dragging: bool,
	request: u64, // the reorder that was asked for last
}

application_drag :: proc(app: ^App, window: ui.Application_Context, event: ui.Drag_Event) {
	if event.drag_type != PUNKS_TAB_DRAG_TYPE || event.source.namespace != PUNKS_TAB_SEMANTIC_NAMESPACE { return }
	drop := &app.tab_drop
	if event.kind == .Started {
		drop^ = {source=event.source.value, dragging=true}
	} else if !drop.dragging || event.source.value != drop.source { return }
	if event.kind == .Cancelled {
		drop^ = {}
	} else if event.target.namespace != PUNKS_TAB_SEMANTIC_NAMESPACE {
		drop.target = 0
	} else if event.target.value != drop.source {
		// The slot of the dragged tab follows the pointer. Over it, the last answer stands.
		drop.target, drop.after = event.target.value, event.position == .After
	}
	if event.kind == .Dropped {
		drop.dragging = false
		if drop.target != 0 {
			send(app, Command{op="tab_reorder", tab_id=drop.source, tab_target_id=drop.target, after=drop.after})
			drop.request = app.next_diagnostic_request_id
		}
	}
	ui.invalidate(window, "the order of the tabs while one is dragged")
}
