package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

TAB_MAX_WIDTH :: 180

tab_strip_width :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 {
	identity := 104*text_scale(rt)+8 if app.viewport_width >= 520 else 0
	// The New tab, pin and settings keys, the end inset and the gaps between them.
	return min(f32(len(app.state.tabs))*TAB_MAX_WIDTH, f32(app.viewport_width)-identity-3*32-6-6*8)
}

render_tab_strip :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	items := make([]alicorn.Tab_Bar_Item, len(app.state.tabs), allocator=context.temp_allocator)
	for tab, index in app.state.tabs {
		items[index] = alicorn.Tab_Bar_Item{
			key=alicorn.key_u64(tab.id),
			label=tab.title,
			tooltip=tab.title,
			selected=tab.id == app.state.active_tab,
			closable=len(app.state.tabs) > 1,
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
	options.animate_drag_reorder = true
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
	punks_tab_reorder_motion(app, ctx, rt, result.item_nodes)
	if result.action == .Select && result.item_index >= 0 && result.item_index < len(app.state.tabs) {
		send(app, Command{op="tab_switch", tab_id=app.state.tabs[result.item_index].id})
	} else if result.action == .Close && result.item_index >= 0 && result.item_index < len(app.state.tabs) {
		send(app, Command{op="tab_close", tab_id=app.state.tabs[result.item_index].id})
	}
	if key_button(app, ctx, "New tab", "punks-new-tab", 32, 30, {label="+", quiet=true, tip="New tab"}) {
		send(app, Command{op="tab_new"})
	}
}

punks_tab_reorder_motion :: proc(
	app: ^App,
	ctx: ^ui.UI,
	rt: ^alicorn.Runtime,
	tab_nodes: []alicorn.Node_ID,
) {
	if app == nil || ctx == nil || rt == nil || len(tab_nodes) != len(app.state.tabs) { return }
	if app.tab_motion_reset_pending {
		intent := ui.Motion_Intent.Settle
		if app.tab_motion_reset_snap { intent = .Snap }
		for node in tab_nodes {
			_ = ui.motion(ctx, node, ui.Motion_Target{
				translation={},
				clip_policy=ui.Motion_Clip_Policy.Follow_Visual,
				has_translation=true,
			}, intent)
		}
		app.tab_reorder_motion_signature = 0
		app.tab_motion_reset_pending = false
		app.tab_motion_reset_snap = false
		return
	}
	if app.tab_drag_source_id == 0 || len(tab_nodes) < 2 { return }

	order := make([]u64, len(app.state.tabs), allocator=context.temp_allocator)
	for tab, index in app.state.tabs { order[index] = tab.id }
	from, target := -1, -1
	for id, index in order {
		if id == app.tab_drag_source_id { from = index }
		if id == app.tab_drag_target_id { target = index }
	}
	if from >= 0 && target >= 0 &&
		(app.tab_drag_position == .Before || app.tab_drag_position == .After) {
		to := target
		if app.tab_drag_position == .After { to += 1 }
		if from < to { to -= 1 }
		to = min(to, len(order)-1)
		if to != from {
			moving := order[from]
			if from < to {
				for index := from; index < to; index += 1 { order[index] = order[index+1] }
			} else {
				for index := from; index > to; index -= 1 { order[index] = order[index-1] }
			}
			order[to] = moving
		}
	}

	first, first_ok := alicorn.node_info(rt, tab_nodes[0])
	second, second_ok := alicorn.node_info(rt, tab_nodes[1])
	stride: f32 = 0
	if first_ok && second_ok { stride = second.bounds.x-first.bounds.x }
	if stride <= 0 { return }

	signature: u64 = 14_695_981_039_346_656_037
	for id in order { signature = (signature ~ id) * 1_099_511_628_211 }
	signature = (signature ~ u64(transmute(u32)stride)) * 1_099_511_628_211
	if signature == app.tab_reorder_motion_signature { return }

	for node, index in tab_nodes {
		if app.state.tabs[index].id == app.tab_drag_source_id { continue }
		destination := index
		for id, proposed_index in order {
			if id == app.state.tabs[index].id { destination = proposed_index; break }
		}
		delta := f32(destination-index)*stride
		_ = ui.motion(ctx, node, ui.Motion_Target{
			translation=ui.Motion_Vector2{x=f64(delta)},
			clip_policy=ui.Motion_Clip_Policy.Follow_Visual,
			has_translation=true,
		}, .Settle)
	}
	app.tab_reorder_motion_signature = signature
}

render_title_row :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	height := title_height(rt)
	if ui.row(ctx, key="application-tabs", height=height, gap=8, align=.End, label="application-tabs") {
		// A narrow window keeps the room for its tabs.
		if app.viewport_width >= 520 {
			if ui.row(ctx, key="identity", width=104*text_scale(rt), height=height, gap=2, align=.Center, clip=true) {
				_ = ui.text(ctx, "", key="identity-inset", style=ui.layout_style(width=8))
				_ = ui.text(ctx, "punks", key="identity-name", size=SIZE_IDENTITY,
					text_style=alicorn.Text_Style{font_weight=800, slant=.Italic})
				if ui.column(ctx, key="identity-dot", width=8, height=20, justify=.End) {
					_ = ui.box(ctx, key="identity-lamp", size=7, radius=3.5, fill=ui.rgb(PLAY))
				}
			}
		}
		render_tab_strip(app, rt, ctx)
		_ = ui.text(ctx, "", key="title-end", style=ui.layout_style(grow=1))
		render_pin(app, ctx)
		render_settings_gear(app, ctx)
		_ = ui.text(ctx, "", key="title-inset", style=ui.layout_style(width=0))
	}
}

application_drag :: proc(app: ^App, window: ui.Application_Context, event: ui.Drag_Event) {
	if event.drag_type != PUNKS_TAB_DRAG_TYPE { return }
	switch event.kind {
	case .Started:
		if event.source.namespace != PUNKS_TAB_SEMANTIC_NAMESPACE { return }
		app.tab_drag_source_id = event.source.value
		app.tab_drag_target_id = event.target.value if event.target.namespace == PUNKS_TAB_SEMANTIC_NAMESPACE else 0
		app.tab_drag_position = event.position
		app.tab_reorder_motion_signature = 0
		app.tab_motion_reset_pending = false
		ui.invalidate(window, "Punks tab drag started")
	case .Target_Changed:
		if app.tab_drag_source_id == 0 || event.source.value != app.tab_drag_source_id { return }
		target_id := event.target.value if event.target.namespace == PUNKS_TAB_SEMANTIC_NAMESPACE else 0
		if target_id != app.tab_drag_target_id || event.position != app.tab_drag_position {
			app.tab_drag_target_id = target_id
			app.tab_drag_position = event.position
			app.tab_reorder_motion_signature = 0
			ui.invalidate(window, "Punks tab reorder target changed")
		}
	case .Dropped:
		if app.tab_drag_source_id != 0 &&
			event.source.namespace == PUNKS_TAB_SEMANTIC_NAMESPACE &&
			event.target.namespace == PUNKS_TAB_SEMANTIC_NAMESPACE &&
			(event.position == .Before || event.position == .After) &&
			event.source.value != event.target.value {
			send(app, Command{
				op="tab_reorder",
				tab_id=event.source.value,
				tab_target_id=event.target.value,
				after=event.position == .After,
			})
		}
		app.tab_drag_source_id = 0
		app.tab_drag_target_id = 0
		app.tab_drag_position = .None
		app.tab_motion_reset_pending = true
		app.tab_motion_reset_snap = true
		app.tab_reorder_motion_signature = 0
		ui.invalidate(window, "Punks tab drag completed")
	case .Cancelled:
		if app.tab_drag_source_id == 0 || event.source.value == app.tab_drag_source_id {
			app.tab_drag_source_id = 0
			app.tab_drag_target_id = 0
			app.tab_drag_position = .None
			app.tab_motion_reset_pending = true
			app.tab_motion_reset_snap = false
			app.tab_reorder_motion_signature = 0
			ui.invalidate(window, "Punks tab drag cancelled")
		}
	}
}
