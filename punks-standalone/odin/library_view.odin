package main

import "core:fmt"
import "core:math"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import tree_view "alikit:tree_view"

TAB_BAR_HEIGHT :: 36
PUNKS_ROW_SEMANTIC_NAMESPACE :: u64(0x50554E4B53524F57)
WAVEFORM_HEIGHT :: 100
WAVEFORM_BARS :: 512
SIMILAR_FOLDER_WIDTH :: 180
SIMILAR_LENGTH_WIDTH :: 72
THUMBNAIL_WIDTH :: 96
DURATION_WIDTH :: 56

format_bytes :: proc(size: u64) -> string {
	if size >= 1024*1024*1024 {
		return fmt.tprintf("%.1f GB", f64(size)/(1024*1024*1024))
	}
	if size >= 1024*1024 {
		return fmt.tprintf("%.1f MB", f64(size)/(1024*1024))
	}
	if size >= 1024 {
		return fmt.tprintf("%.1f KB", f64(size)/1024)
	}
	return fmt.tprintf("%d B", size)
}

// format_length is empty for a length not known.
format_length :: proc(seconds: f64) -> string {
	if seconds <= 0 { return "" }
	if seconds < 60 { return fmt.tprintf("%.2f s", seconds) }
	whole := int(seconds+0.5)
	return fmt.tprintf("%d:%02d", whole/60, whole%60)
}

path_basename :: proc(value: string) -> string {
	start := 0
	for index := 0; index < len(value); index += 1 {
		if value[index] == '/' || value[index] == '\\' {
			start = index+1
		}
	}
	return value[start:]
}

audition_playback_progress :: proc(playback: Playback) -> (fraction: f32, available: bool) {
	if playback.status != "playing" && playback.status != "paused" { return }
	if playback.duration <= 0 || math.is_nan(playback.duration) || math.is_inf(playback.duration) ||
		math.is_nan(playback.position) || math.is_inf(playback.position) {
		return
	}
	position := clamp(playback.position, 0, playback.duration)
	return f32(position/playback.duration), true
}

audition_line_shape :: proc(start, end: [2]f32) -> alicorn.Surface_Shape {
	dx, dy := end[0]-start[0], end[1]-start[1]
	return alicorn.surface_shape_cubic_bezier({
		start,
		{start[0]+dx/3, start[1]+dy/3},
		{start[0]+2*dx/3, start[1]+2*dy/3},
		end,
	})
}

audition_play_pause_button :: proc(
	ctx: ^ui.UI,
	label: string,
	disabled, playing: bool,
	progress: f32,
	diameter: f32,
) -> (id: alicorn.Node_ID, activated: bool) {
	if ctx == nil || ctx.runtime == nil || diameter <= 0 { return }
	progress_value := clamp(progress, 0, 1)
	id, activated = alicorn.button_begin(
		ctx,
		label,
		key=alicorn.key_string("audition-start-pause"),
		style=ui.layout_style(.Column, width=diameter, height=diameter, align=.Center, justify=.Center),
		state=alicorn.Button_State{disabled=disabled},
		content_style=alicorn.button_content_style(.Center, .Center, padding_x=0, padding_y=0),
		presentation=.Custom,
		pointer_hit_shape=.Circle,
	)
	if id == 0 { return }
	if progress_value > 0 {
		_ = alicorn.semantic_augment(ctx,
			description=fmt.tprintf("Playback progress %.0f percent", f64(progress_value*100)))
	}

	columns := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	rows := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	transparent := ui.Color{0, 0, 0, 0}
	grid := alicorn.grid_begin(ctx, alicorn.key_string("audition-play-layers"), columns[:], rows[:],
		style=ui.layout_style(width=diameter, height=diameter), label="audition playback control")
	if grid != 0 {
		full_style := ui.layout_style(width=diameter, height=diameter)
		face := alicorn.surface_begin(ctx, .Subtle_Surface,
			key=alicorn.key_string("audition-play-face"), style=full_style,
			shape=alicorn.surface_shape_circle(), fill=alicorn.style_color(ctx, .Subtle_Surface),
			label="playback control face")
		// Variant C: a private multi-stop radial highlight on the existing face.
		play_gradient := alicorn.issue248_radial_gradient{
			center={0.32, 0.24}, radii={0.68, 0.68}, count=3,
		}
		play_gradient.stops[0] = {position=0.0, color=ui.rgb(0x76988A)}
		play_gradient.stops[1] = {position=0.38, color=ui.rgb(0x43534D)}
		play_gradient.stops[2] = {position=1.0, color=alicorn.style_color(ctx, .Subtle_Surface)}
		_ = alicorn.issue248_surface_radial_gradient_set(ctx.runtime, face, play_gradient)
		_ = alicorn.visual_part_attach(ctx, face, id, alicorn.visual_part_core(.Surface))
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, face, 0, 0)

		hover := alicorn.surface_begin(ctx, .Accent_Hover,
			key=alicorn.key_string("audition-play-hover"), style=full_style,
			shape=alicorn.surface_shape_arc(-1.5707963, 6.2831853, radius=0.46),
			fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Accent_Hover), width=1.5},
			label="playback hover ring")
		_ = alicorn.visual_part_attach(ctx, hover, id, alicorn.visual_part_core(.Overlay), .Owner_Hovered)
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, hover, 0, 0)

		track := alicorn.surface_begin(ctx, .Border,
			key=alicorn.key_string("audition-play-track"), style=full_style,
			shape=alicorn.surface_shape_arc(-1.5707963, 6.2831853, radius=0.46),
			fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Border), width=2},
			label="playback progress track")
		_ = alicorn.visual_part_attach(ctx, track, id, alicorn.visual_part_core(.Indicator))
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, track, 0, 0)

		if progress_value > 0 {
			sweep := max(0.0001, 6.2831853*progress_value)
			progress_arc := alicorn.surface_begin(ctx, .Accent,
				key=alicorn.key_string("audition-play-progress"), style=full_style,
				shape=alicorn.surface_shape_arc(-1.5707963, sweep, radius=0.46),
				fill=transparent,
				stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Accent), width=2.8},
				label="playback progress")
			_ = alicorn.visual_part_attach(ctx, progress_arc, id, alicorn.visual_part_core(.Selected_Indicator))
			alicorn.surface_end(ctx)
			_ = alicorn.grid_cell(ctx, progress_arc, 0, 0)
		}

		focus_ring := alicorn.surface_begin(ctx, .Focus,
			key=alicorn.key_string("audition-play-focus"), style=full_style,
			shape=alicorn.surface_shape_circle(), fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Focus), width=2},
			stroke_placement=.Inside,
			label="keyboard focus ring")
		_ = alicorn.visual_part_attach(ctx, focus_ring, id,
			alicorn.visual_part_core(.Focus_Indicator), .Owner_Focus_Visible)
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, focus_ring, 0, 0)

		glyph_color := alicorn.style_color(ctx, .Text)
		if disabled { glyph_color = alicorn.style_color(ctx, .Muted_Text) }
		glyph_style := ui.layout_style(width=diameter, height=diameter)
		if playing {
			pause_id := alicorn.container_begin(ctx, .Container, key=alicorn.key_string("audition-pause-glyph"),
				style=ui.layout_style(.Row, width=18, height=20, gap=5, align=.Center, justify=.Center),
				label="pause symbol")
			if pause_id != 0 {
				for index in 0..<2 {
					bar := alicorn.surface_begin(ctx, .Text,
						key=alicorn.key_u64(u64(index+1)),
						style=ui.layout_style(.Column, width=4, height=17),
						shape=alicorn.surface_shape_uniform_corner_radius(2),
						fill=glyph_color, label="pause bar")
					_ = bar
					alicorn.surface_end(ctx)
				}
				alicorn.container_end(ctx)
				_ = alicorn.grid_cell(ctx, pause_id, 0, 0, align_x=.Center, align_y=.Center)
			}
		} else {
			triangle := [3][2]f32{{0.41, 0.29}, {0.41, 0.71}, {0.66, 0.5}}
			for index in 0..<3 {
				line := alicorn.surface_begin(ctx, .Text,
					key=alicorn.key_u64(u64(index+1)), style=glyph_style,
					shape=audition_line_shape(triangle[index], triangle[(index+1)%3]),
					fill=transparent,
					stroke=alicorn.Paint_Stroke{color=glyph_color, width=3.2},
					label="play symbol stroke")
				alicorn.surface_end(ctx)
				_ = alicorn.grid_cell(ctx, line, 0, 0)
			}
		}
		alicorn.grid_end(ctx)
	}
	alicorn.button_end(ctx)
	return
}

punks_entry_button :: proc(
	ctx: ^ui.UI,
	item: Entry,
	selected: bool,
	columns: bool,
	similar: bool,
	row_height: f32,
	roles: Punks_Style_Roles,
	app: ^App,
	list: alicorn.Semantic_Collection_Handle,
	position: int,
) -> bool {
	style := ui.layout_style(.Row, width=-1, height=row_height, padding=6, gap=9, align=.Center, clip=true)
	id, activated := alicorn.button_begin(
		ctx,
		"",
		key=alicorn.key_string(item.id),
		style=style,
		state=alicorn.Button_State{selected=selected},
		content_style=alicorn.button_content_style(.Start, .Center, padding_x=8, padding_y=0),
		variant=.Quiet,
	)
	if id == 0 {
		return false
	}
	states: alicorn.Semantic_States
	if selected { states = alicorn.semantic_states_add(states, .Selected) }
	_ = alicorn.semantic_collection_item(ctx, list, u64(position), alicorn.Semantic_Node_Description{
		id=punks_row_semantic_id(item.id), role=.List_Box_Option, label=item.name,
		states=states, actions=alicorn.semantic_actions_add({}, .Press),
	})
	_ = alicorn.tooltip(ctx, item.name)
	icon_id := alicorn.Icon_ID.File
	if item.directory {
		icon_id = .Folder_Closed
	}
	rail := ui.box(ctx, key="entry-selection-rail", width=3, height=max(10, row_height-12),
		fill=alicorn.style_color(ctx, .Accent), radius=1.5)
	_ = alicorn.visual_part_attach(ctx, rail, id, roles.selection_rail, .Owner_Selected_Or_Hovered)
	icon := ui.icon(ctx, icon_id, size=16)
	_ = alicorn.visual_part_attach(ctx, icon, id, alicorn.visual_part_core(.Icon))
	name := ui.text(ctx, item.name, key="entry-name", size=14,
		style=ui.layout_style(width=-1, grow=1),
		text_style=alicorn.Text_Style{overflow=.Ellipsis})
	_ = alicorn.visual_part_attach(ctx, name, id, alicorn.visual_part_core(.Label))
	if columns {
		render_thumbnail(app, ctx, item, THUMBNAIL_WIDTH, row_height-12, alicorn.style_color(ctx, .Accent))
		// Similar sounds have their own length column.
		if !similar {
			length := ui.text(ctx, format_length(item.seconds), key="entry-duration", size=12,
				style=ui.layout_style(width=DURATION_WIDTH), color=alicorn.style_color(ctx, .Muted_Text))
			_ = alicorn.visual_part_attach(ctx, length, id, alicorn.visual_part_core(.Content))
		}
	}
	if similar {
		// Where a match lives matters more than its format.
		muted := alicorn.style_color(ctx, .Muted_Text)
		folder := ui.text(ctx, item.folder, key="entry-folder", style=ui.layout_style(width=SIMILAR_FOLDER_WIDTH),
			text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=muted)
		_ = alicorn.visual_part_attach(ctx, folder, id, alicorn.visual_part_core(.Content))
		if columns {
			length := ui.text(ctx, fmt.tprintf("%.2f s", item.active_ms/1000), key="entry-length",
				style=ui.layout_style(width=SIMILAR_LENGTH_WIDTH), color=muted)
			_ = alicorn.visual_part_attach(ctx, length, id, alicorn.visual_part_core(.Content))
		}
	} else if columns && !item.directory {
		format := ui.text(
			ctx,
			item.format,
			key="entry-format",
			style=ui.layout_style(width=76),
			color=alicorn.style_color(ctx, .Muted_Text),
	)
		_ = alicorn.visual_part_attach(ctx, format, id, alicorn.visual_part_core(.Content))
		size := ui.text(
			ctx,
			format_bytes(item.size),
			key="entry-size",
			style=ui.layout_style(width=88),
			color=alicorn.style_color(ctx, .Muted_Text),
		)
		_ = alicorn.visual_part_attach(ctx, size, id, alicorn.visual_part_core(.Content))
		} else if columns {
		folder_label := ui.text(ctx, "Folder", style=ui.layout_style(width=76), color=alicorn.style_color(ctx, .Muted_Text))
		_ = alicorn.visual_part_attach(ctx, folder_label, id, alicorn.visual_part_core(.Content))
		_ = ui.text(ctx, "", style=ui.layout_style(width=88))
	}
	alicorn.button_end(ctx)
	return activated
}

// A row keeps one semantic identity while it scrolls in and out of view.
punks_row_semantic_id :: proc(id: string) -> alicorn.Semantic_ID {
	return {namespace=PUNKS_ROW_SEMANTIC_NAMESPACE, value=u64(punks_folder_item_id(id))}
}

// results_list describes the rows as a list, so that they leave the
// accessibility tree with their listing and keep their positions in it. The
// selected row stays described while it is scrolled out of view. The list has no
// selected_id: Alicorn would keep it, and that row, after the list is gone.
results_list :: proc(app: ^App, ctx: ^ui.UI, node: alicorn.Node_ID, first, last: int) -> alicorn.Semantic_Collection_Handle {
	list := alicorn.semantic_collection_begin(ctx, node,
		alicorn.Semantic_ID{namespace=PUNKS_ROW_SEMANTIC_NAMESPACE, value=1}, .List_Box, "Audio results",
		u64(app.state.total), realized_first=u64(first), realized_last=u64(last))
	position := int(app.state.selected_index)
	if position >= 0 && (position < first || position >= last) && len(app.state.selected.id) > 0 {
		_ = alicorn.semantic_collection_virtual_item(ctx, list, u64(position), alicorn.Semantic_Node_Description{
			id=punks_row_semantic_id(app.state.selected.id), role=.List_Box_Option, label=app.state.selected.name,
			states=alicorn.semantic_states_add({}, .Selected),
		})
	}
	return list
}

results_scrollbar_update :: proc(app: ^App, rt: ^alicorn.Runtime) -> (changed: bool) {
	visible := app.state.total > 0 && alicorn.scroll_region_state(rt, app.list_node).vertical_bar_visible
	changed = visible != app.list_scrollbar
	app.list_scrollbar = visible
	return
}

punks_folder_item_id :: proc(value: string) -> tree_view.Item_ID {
	hash: u64 = 14_695_981_039_346_656_037
	for character in value { hash = (hash ~ u64(character)) * 1_099_511_628_211 }
	if hash == 0 { hash = 1 }
	return tree_view.Item_ID(hash)
}

punks_folder_tree_window :: proc(app: ^App) -> tree_view.Window {
	if app == nil { return {} }
	window := tree_view.Window{
		total_count=app.state.folder_count,
		offset=0,
		revision=app.state.listing_revision,
	}
	if app.folders.listing_revision != app.state.listing_revision { return window }
	window.offset = app.state.folder_offset
	items := make([]tree_view.Item, len(app.folders.entries), allocator=context.temp_allocator)
	for folder, index in app.folders.entries {
		items[index] = tree_view.Item{
			id=punks_folder_item_id(folder.id),
			label=folder.name,
		}
	}
	window.items = items
	return window
}

punks_folder_tree_icon :: proc(_data: rawptr, _item: tree_view.Item) -> alicorn.Icon_ID {
	return .Folder_Closed
}

punks_folder_tree_row_hook :: proc(_data: rawptr, ctx: ^ui.UI, item: tree_view.Item, _semantic: alicorn.Semantic_ID) {
	_ = alicorn.tooltip(ctx, item.label)
}

punks_folder_tree_apply_event :: proc(app: ^App, event: tree_view.Event) {
	if app == nil { return }
	if event.kind == .Range_Requested {
		offset := max(0, event.index-4)
		if app.requested_folder_revision != app.state.listing_revision || app.requested_folder_offset != offset {
			send(app, Command{op="folder_window", offset=offset, listing_revision=app.state.listing_revision})
			app.requested_folder_revision = app.state.listing_revision
			app.requested_folder_offset = offset
		}
		return
	}
	if event.kind != .Pressed && event.kind != .Activated { return }
	if app.folders.listing_revision != app.state.listing_revision { return }
	for folder in app.folders.entries {
		if punks_folder_item_id(folder.id) == event.id {
			send(app, Command{
				op="enter_folder",
				id=folder.id,
				index=folder.index,
				listing_revision=app.state.listing_revision,
			})
			return
		}
	}
}

render_folder_tree :: proc(app: ^App, ctx: ^ui.UI) {
	if app.folder_tree_revision != app.state.listing_revision {
		app.folder_tree = {}
		app.folder_tree_revision = app.state.listing_revision
	}
	window := punks_folder_tree_window(app)
	event := tree_view.build(ctx, &app.folder_tree, window,
		alicorn.key_string("library-folder-tree"),
		tree_view.Options{
			accessible_label="Folders in this location",
			empty_label="No folders here",
			loading_label="Loading folders…",
			row_height=FOLDER_ROW_HEIGHT,
			row_padding=6,
			row_gap=10,
			hide_disclosure=true,
			icon_proc=punks_folder_tree_icon,
			row_hook_proc=punks_folder_tree_row_hook,
		},
	)
	app.folder_node = app.folder_tree.scroll_node
	punks_folder_tree_apply_event(app, event)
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
	options.max_tab_width = 180
	options.height = TAB_BAR_HEIGHT
	options.close_policy = .Selected_Or_Hover
	options.drag_preview_mode = .Source_Subtree
	options.drag_tracking = alicorn.DRAG_TRACKING_HORIZONTAL_MAGNETIC
	options.presentation = .Compact
	options.gap = 0
	options.appearance = .Connected
	options.animate_drag_reorder = true
	options.selected_fill = alicorn.style_color(ctx, .Subtle_Surface)
	options.selected_text = alicorn.style_color(ctx, .Text)
	options.selected_fill_set = true
	options.drag_type = PUNKS_TAB_DRAG_TYPE
	result := alicorn.tab_bar(
		ctx,
		alicorn.key_string("punks-library-tabs"),
		items[:],
		options,
		ui.layout_style(.Row, height=TAB_BAR_HEIGHT, grow=1, clip=true),
	)
	punks_tab_reorder_motion(app, ctx, rt, result.item_nodes)
	if result.action == .Select && result.item_index >= 0 && result.item_index < len(app.state.tabs) {
		send(app, Command{op="tab_switch", tab_id=app.state.tabs[result.item_index].id})
	} else if result.action == .Close && result.item_index >= 0 && result.item_index < len(app.state.tabs) {
		send(app, Command{op="tab_close", tab_id=app.state.tabs[result.item_index].id})
	}
	if ui.button(ctx, "+", key="punks-new-tab", width=32, height=32, variant=.Toolbar) {
		send(app, Command{op="tab_new"})
	}
	_ = alicorn.semantic_description(ctx, .Button, "New tab", actions=alicorn.semantic_actions_add({}, .Press))
	_ = alicorn.tooltip(ctx, "New tab")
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
	if ui.row(ctx, key="application-tabs", height=42, gap=12, align=.Center, label="application-tabs") {
		_ = ui.text(ctx, "punks.", size=24, style=ui.layout_style(width=92),
			text_style=alicorn.Text_Style{font_weight=600})
		render_tab_strip(app, rt, ctx)
	}
}

render_breadcrumbs :: proc(app: ^App, ctx: ^ui.UI) {
	count := len(app.state.breadcrumbs)
	if count == 0 {
		_ = ui.text(ctx, "Choose a folder to start browsing", color=alicorn.style_color(ctx, .Muted_Text))
		return
	}
	if count > 4 {
		if ui.button(
			ctx,
			app.state.breadcrumbs[0],
			key=alicorn.key_string("breadcrumb-root"),
			width=96,
			height=32,
			variant=.Quiet,
			content_style=alicorn.button_content_style(.Start, .Center, padding_x=4, padding_y=0),
		) {
			send(app, Command{op="breadcrumb", index=0})
		}
		_ = ui.text(ctx, "›", color=alicorn.style_color(ctx, .Muted_Text))
		if ui.button(
			ctx,
			"…",
			key=alicorn.key_string("breadcrumb-overflow"),
			width=32,
			height=32,
			variant=.Quiet,
		) {
			send(app, Command{op="breadcrumb", index=count-4})
		}
		_ = ui.text(ctx, "›", color=alicorn.style_color(ctx, .Muted_Text))
		for index := count-3; index < count; index += 1 {
			if index > count-3 {
				_ = ui.text(ctx, "›", color=alicorn.style_color(ctx, .Muted_Text))
			}
			if ui.button(
				ctx,
				app.state.breadcrumbs[index],
				key=alicorn.key_u64(u64(index)+0xB000),
				width=128,
				height=32,
				variant=.Quiet,
				content_style=alicorn.button_content_style(.Start, .Center, padding_x=4, padding_y=0),
			) {
				send(app, Command{op="breadcrumb", index=index})
			}
		}
		return
	}
	for name, index in app.state.breadcrumbs {
		if index > 0 {
			_ = ui.text(ctx, "›", color=alicorn.style_color(ctx, .Muted_Text))
		}
		if ui.button(
			ctx,
			name,
			key=alicorn.key_u64(u64(index)+0xB000),
			width=128,
			height=32,
			variant=.Quiet,
			content_style=alicorn.button_content_style(.Start, .Center, padding_x=4, padding_y=0),
		) {
			send(app, Command{op="breadcrumb", index=index})
		}
	}
}

render_location_toolbar :: proc(app: ^App, ctx: ^ui.UI) {
	if ui.row(ctx, height=36, gap=8, align=.Center, label="location-toolbar") {
		if ui.button(
			ctx,
			"Up",
			key=alicorn.key_string("navigate-up"),
			width=48,
			height=32,
			state=ui.Button_State{disabled=!app.state.can_navigate_up},
			variant=.Quiet,
		) {
			send(app, Command{op="up"})
		}
		if ui.row(ctx, grow=1, height=32, gap=4, align=.Center, clip=true, label="location-breadcrumbs") {
			render_breadcrumbs(app, ctx)
		}
		if ui.button(ctx, "Open folder", key=alicorn.key_string("open-folder"), width=104, height=32, variant=.Toolbar) {
			open_folder(app, ui.window_of(ctx))
		}
	}
	if ui.row(ctx, height=38, gap=10, align=.Center, label="search-toolbar") {
		field := ui.text_field(
			ctx,
			"Search",
			&app.search,
			key=alicorn.key_string("search"),
			style=ui.layout_style(.Row, grow=1, height=36),
		)
		app.search_node = field.node
		if field.changed {
			app.pending_search = true
			_ = ui.schedule_after(ctx, .Frequent, 150_000_000)
		}
		if field.submitted {
			app.pending_search = false
			_ = ui.cancel_scheduled_wake(ui.window_of(ctx), .Frequent)
			send(app, Command{op="search", query=app.search.text})
		}
		count_label := fmt.tprintf("%d results", app.state.total)
		_ = ui.text(ctx, count_label, color=alicorn.style_color(ctx, .Muted_Text))
	}
}

render_sidebar :: proc(app: ^App, ctx: ^ui.UI) {
	if ui.panel(
		ctx,
		key=alicorn.key_string("library-sidebar-surface"),
		height=-1,
		grow=1,
		padding=12,
		gap=10,
		clip=true,
		radius=5,
		label="Library",
		material=app.materials.recessed,
		physical_height=-1.75,
	) {
		_ = ui.text(ctx, "LIBRARY", size=12, color=alicorn.style_color(ctx, .Muted_Text))
		location := "No folder selected"
		if len(app.state.breadcrumbs) > 0 {
			location = app.state.breadcrumbs[len(app.state.breadcrumbs)-1]
		}
		_ = ui.text(ctx, location, size=17)
		_ = ui.text(ctx, "FOLDERS", size=12, color=alicorn.style_color(ctx, .Muted_Text))
		if len(app.state.breadcrumbs) == 0 {
			app.folder_node = 0
			_ = ui.text(ctx, "Open a sample folder to browse its subfolders.", color=alicorn.style_color(ctx, .Muted_Text))
		} else {
			render_folder_tree(app, ctx)
		}
	}
}

render_results :: proc(app: ^App, ctx: ^ui.UI) {
	columns := app.viewport_width >= 900
	if ui.panel(
		ctx,
		key=alicorn.key_string("results-surface"),
		height=-1,
		grow=1,
		padding=punks_style_length(ctx, app.style_roles.workspace_inset, 10),
		gap=punks_style_length(ctx, app.style_roles.pane_gap, 4)*0.4,
		clip=true,
		fill=alicorn.style_color(ctx, .Editor_Background),
		radius=5,
		stroke=ui.border(1, alicorn.style_color(ctx, .Border)),
		label="Audio files",
		material=app.materials.recessed,
		physical_height=-1.75,
	) {
		if ui.row(ctx, height=30, padding=6, gap=10, align=.Center, label="results-column-headings") {
			// Line up with the rows, whose selection rail comes first.
			_ = ui.text(ctx, "", key="results-heading-rail", style=ui.layout_style(width=2))
			_ = ui.icon(ctx, .File, size=16)
			_ = ui.text(ctx, "Name", key="results-heading-name", style=ui.layout_style(grow=1), color=alicorn.style_color(ctx, .Muted_Text))
			if columns {
				_ = ui.text(ctx, "Shape", style=ui.layout_style(width=THUMBNAIL_WIDTH), color=alicorn.style_color(ctx, .Muted_Text))
				if !app.state.similar.listed {
					_ = ui.text(ctx, "Time", style=ui.layout_style(width=DURATION_WIDTH), color=alicorn.style_color(ctx, .Muted_Text))
				}
			}
			if app.state.similar.listed {
				_ = ui.text(ctx, "Folder", style=ui.layout_style(width=SIMILAR_FOLDER_WIDTH), color=alicorn.style_color(ctx, .Muted_Text))
				if columns {
					_ = ui.text(ctx, "Length", style=ui.layout_style(width=SIMILAR_LENGTH_WIDTH), color=alicorn.style_color(ctx, .Muted_Text))
				}
			} else if columns {
				_ = ui.text(ctx, "Format", key="results-heading-format", style=ui.layout_style(width=76), color=alicorn.style_color(ctx, .Muted_Text))
				_ = ui.text(ctx, "Size", key="results-heading-size", style=ui.layout_style(width=88), color=alicorn.style_color(ctx, .Muted_Text))
			}
			// The rows give up this much to the scrollbar; the row gap is part of it.
			if app.list_scrollbar {
				_ = ui.text(ctx, "", key="results-heading-scrollbar", style=ui.layout_style(width=alicorn.SCROLLBAR_THICKNESS-10))
			}
		}
		if app.state.total == 0 && !app.state.searching {
			message := "Open a folder to browse audio"
			if len(app.state.breadcrumbs) > 0 {
				message = "No matching audio files"
			}
			if app.state.similar.listed { message = "No similar sounds here" }
			_ = ui.text(ctx, message, style=ui.layout_style(grow=1), color=alicorn.style_color(ctx, .Muted_Text))
		} else if list, opened := ui.virtual_list(
			ctx,
			app.state.total,
			ROW_HEIGHT,
			key=alicorn.key_string("audio-results"),
			grow=1,
			label="Audio results",
			focusable=true,
		); opened {
			app.list_node = list.scroll.id
			first, last := list.first, list.last
			rows := results_list(app, ctx, list.scroll.id, first, last)
			for position := first; position < last; position += 1 {
				local := position-app.window.offset
				if local >= 0 && local < len(app.window.entries) &&
					app.window.listing_revision == app.state.listing_revision {
					row := app.window.entries[local]
					if punks_entry_button(ctx, row, i64(position) == app.state.selected_index, columns, app.state.similar.listed, ROW_HEIGHT, app.style_roles, app, rows, position) {
						op := "select"
						if row.directory {
							op = "enter"
						}
						send(app, Command{
							op=op,
							id=row.id,
							index=row.index,
							listing_revision=app.state.listing_revision,
							audition=!row.directory,
						})
					}
				} else {
					_ = ui.text(ctx, "Loading…", style=ui.layout_style(height=ROW_HEIGHT))
				}
			}
			outside_window := first < app.window.offset || last > app.window.offset+len(app.window.entries)
			if app.state.ready && last > first && outside_window {
				offset := max(0, first-8)
				if app.requested_revision != app.state.listing_revision || app.requested_offset != offset {
					send(app, Command{
						op="window",
						offset=offset,
						listing_revision=app.state.listing_revision,
					})
					app.requested_revision = app.state.listing_revision
					app.requested_offset = offset
				}
			}
		}
	}
}

render_audio_deck :: proc(app: ^App, ctx: ^ui.UI) {
	layout := audition_layout(app, ctx)
	deck_inset := punks_style_length(ctx, app.style_roles.deck_inset, 12)
	if ui.panel(
		ctx,
		key=alicorn.key_string("audition-deck"),
		sizing=ui.sizing(height=ui.logical(layout.height)),
		padding=deck_inset,
		gap=layout.gap,
		clip=true,
		radius=5,
		stroke=ui.border(1, alicorn.style_color(ctx, .Border)),
		label="Audition",
		material=alicorn.MATERIAL_FLAT,
	) {
		// Variant C replaces the baseline bevel with a private, owner-relative
		// three-stop surface gradient and one independently tuned soft shadow.
		deck_owner := alicorn.current_node_parent(ctx)
		deck_gradient := alicorn.Issue248_Linear_Gradient{
			kind=.Linear, axis=.Vertical, count=3,
		}
		deck_gradient.stops[0] = {position=0.0, color=ui.rgb(0x283335)}
		deck_gradient.stops[1] = {position=0.52, color=ui.rgb(0x20292B)}
		deck_gradient.stops[2] = {position=1.0, color=ui.rgb(0x171E20)}
		_ = alicorn.issue248_surface_gradient_set(ctx.runtime, deck_owner, deck_gradient)
		deck_shadow := alicorn.Issue248_Surface_Effect_Stack{count=1}
		deck_shadow.layers[0] = alicorn.Issue248_Surface_Effect_Layer{
			kind=.Outer_Shadow,
			color=ui.Color{0.015, 0.024, 0.026, 0.46},
			offset={0, 2}, softness=6, strength=0.56,
		}
		_ = alicorn.issue248_surface_effect_stack_set(ctx.runtime, deck_owner, deck_shadow)
		// Preserve main's restrained accent line as positioned decoration. It
		// stays inside the panel's top padding and doesn't alter the deck layout.
		deck_highlight_color := alicorn.style_color(ctx, .Accent)
		deck_highlight_color.a *= 0.34
		deck_highlight := alicorn.surface_begin(
			ctx,
			alicorn.surface_core_color_role(.Accent),
			key=alicorn.key_string("audition-deck-highlight"),
			style=ui.layout_style(.Row, width=-1, height=2),
			shape=alicorn.Surface_Shape{kind=.Rounded_Rectangle, corner_radius=1},
			fill=deck_highlight_color,
			label="audition-deck-highlight",
		)
		alicorn.surface_end(ctx)
		if deck_highlight != 0 {
			_ = alicorn.position_child(ctx, deck_highlight,
				alicorn.positioned(0, 1-deck_inset, width_mode=.Fill_Available, clip=true))
		}
		if ui.row(ctx, key="audition-track-info", height=layout.header, gap=10, align=.Center, clip=true, label="audition-track-info") {
			name := app.state.selected.name
			source := app.state.selected.path
			if len(app.state.waveform_file) > 0 && waveform_ready(app) { source = app.state.waveform_file; name = path_basename(source) }
			if app.state.playback.status == "loading" && len(app.state.playback.file) > 0 {
				source = app.state.playback.file
				name = path_basename(source)
			}
			deck := app_audition_view(app).deck
			if deck == .Load_Failed {
				source = app.state.error_file
				name = path_basename(source)
			}
			if len(name) == 0 { name = "Select an audio file" }
			indicator_color := alicorn.style_color(ctx, .Muted_Text)
			indicator_opacity := f64(0.38)
			switch deck {
			case .Playing:
				indicator_color = punks_style_color(ctx, app.style_roles.active_status, alicorn.style_color(ctx, .Accent))
				indicator_opacity = 1
			case .Paused:
				indicator_color = alicorn.style_color(ctx, .Accent_Hover)
				indicator_opacity = 0.72
			case .Loading, .Seeking:
				indicator_color = alicorn.style_color(ctx, .Accent_Hover)
				indicator_opacity = 0.82
			case .Load_Failed:
				indicator_color = alicorn.style_color(ctx, .Danger)
				indicator_opacity = 1
			case .Nothing_Selected, .Ready:
			}
			indicator := ui.box(ctx, key=alicorn.key_string("audition-status-indicator"),
				size=10, fill=indicator_color, radius=5)
			intent := ui.Motion_Intent.Settle
			if !app.status_indicator_initialized {
				intent = .Snap
				app.status_indicator_initialized = true
			}
			_ = ui.motion(ctx, indicator,
				ui.Motion_Target{opacity=indicator_opacity, has_opacity=true}, intent)
			_ = ui.text(ctx, name, key="audition-track-name", size=17,
				style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
			_ = alicorn.tooltip(ctx, source if len(source) > 0 else name)
			metadata := ""
			if source == app.state.selected.path && len(app.state.selected.format) > 0 {
				metadata = fmt.tprintf("%s %s", app.state.selected.format, format_bytes(app.state.selected.size))
			}
			_ = ui.text(ctx, metadata, key="audition-track-metadata",
				style=ui.layout_style(width=120*layout.text_scale),
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=alicorn.style_color(ctx, .Muted_Text))
			if len(metadata) > 0 { _ = alicorn.tooltip(ctx, metadata) }
		}
		render_waveform(app, ctx, layout)
		if ui.row(ctx, key="audition-transport", height=layout.transport, gap=8, align=.Center, clip=true, label="audition-transport") {
			if ui.button(
				ctx,
				"Previous",
				key=alicorn.key_string("audition-previous"),
				width=78,
				height=layout.transport,
				state=ui.Button_State{disabled=len(app.state.selected.id) == 0},
				variant=.Quiet,
			) {
				send(app, Command{op="step", delta=-1, audition=true})
			}
			playing := app.state.playback.status == "playing"
			paused := app.state.playback.status == "paused"
			loading := app.state.playback.status == "loading"
			play_label := "Start"
			play_op := "play"
			play_disabled := len(app.state.selected.id) == 0 || app.state.selected.directory
			if playing {
				play_label = "Pause"
				play_op = "pause"
				play_disabled = false
			} else if paused {
				play_op = "resume"
				play_disabled = false
			} else if loading {
				play_disabled = true
			}
			progress, progress_available := audition_playback_progress(app.state.playback)
			if !progress_available { progress = 0 }
			if _, clicked := audition_play_pause_button(
				ctx, play_label, play_disabled, playing, progress, layout.play_control,
			); clicked {
				send(app, Command{op=play_op})
			}
			if ui.button(
				ctx,
				"Stop",
				key=alicorn.key_string("audition-stop"),
				width=60,
				height=layout.transport,
				state=ui.Button_State{disabled=app.state.playback.status == "idle"},
				variant=.Quiet,
			) {
				send(app, Command{op="stop"})
			}
			if ui.button(
				ctx,
				"Next",
				key=alicorn.key_string("audition-next"),
				width=66,
				height=layout.transport,
				// With nothing selected, the backend steps to the first row.
				state=ui.Button_State{disabled=app.state.total == 0},
				variant=.Quiet,
			) {
				send(app, Command{op="step", delta=1, audition=true})
			}
			// Where it would not fit, the row menu and S still offer it.
			if f32(app.viewport_width) >= 600*layout.text_scale {
				if ui.button(
					ctx,
					"Find similar",
					key=alicorn.key_string("audition-find-similar"),
					width=100*layout.text_scale,
					height=layout.transport,
					state=ui.Button_State{disabled=!can_find_similar(app)},
					variant=.Quiet,
				) {
					find_similar(app, audition_path(app))
				}
				_ = alicorn.tooltip(ctx, "Find sounds like this one (S)")
			}
		}
		if ui.row(ctx, key="audition-volume-row", height=layout.volume, gap=8, align=.Center, clip=true, label="audition-volume-row") {
			volume := app.state.volume
			if ui.slider_f32(
				ctx,
				"Volume",
				&volume,
				0,
				1,
				step=0.01,
				key=alicorn.key_string("audition-volume"),
				height=layout.volume,
				grow=1,
			) {
				send(app, Command{op="volume", value=volume})
			}
			_ = ui.text(
				ctx,
				fmt.tprintf("%.0f%%", f64(volume*100)),
				key="audition-volume-value",
				style=ui.layout_style(width=42*layout.text_scale),
				text_style=alicorn.Text_Style{overflow=.Ellipsis},
				color=alicorn.style_color(ctx, .Muted_Text),
			)
		}
	}
}

render_workspace :: proc(app: ^App, rt: ^alicorn.Runtime, ctx: ^ui.UI) {
	// A scoped UI helper must enclose its children in its positive if block.
	// Filling panes use height=-1; the helper default is content-sized.
	if ui.panel(ctx, key="punks-workspace", height=-1, grow=1,
		padding=punks_style_length(ctx, app.style_roles.workspace_inset, 10),
		gap=punks_style_length(ctx, app.style_roles.pane_gap, 8),
		clip=true, fill=alicorn.style_color(ctx, .Window_Background)) {
		render_title_row(app, rt, ctx)
		split := alicorn.split_begin(
			ctx, alicorn.key_string("punks-library-split"), .Horizontal, 216,
			min_first=170, min_second=360,
			style=ui.layout_style(.Row, grow=1, gap=8, clip=true),
			label="Punks library workspace",
		)
		alicorn.split_first_begin(ctx, split)
		render_sidebar(app, ctx)
		alicorn.split_first_end(ctx, split)
		alicorn.split_divider(ctx, split, thickness=2, hit_size=10)
		alicorn.split_second_begin(ctx, split)
		if ui.column(ctx, height=-1, grow=1, gap=8, clip=true, label="audio-browser-main") {
			render_location_toolbar(app, ctx)
			render_similar(app, ctx)
			render_results(app, ctx)
			render_audio_deck(app, ctx)
		}
		alicorn.split_second_end(ctx, split)
		alicorn.split_end(ctx, split)
		message := fmt.tprintf("%d items", app.state.total)
		if summary := index_summary(app); similar_open(app) && len(summary) > 0 { message = summary }
		if app.state.indexing.active {
			message = fmt.tprintf("Indexing sounds in %s: %d / %d", folder_label(app.state.indexing.library),
				app.state.indexing.done, app.state.indexing.total)
		}
		if !app.state.ready { message = "Starting backend…" }
		if app.state.searching { message = "Searching audio…" }
		if app.state.scanning && app.state.scan_total > 0 {
			message = fmt.tprintf("Indexing %d / %d", app.state.scan_done, app.state.scan_total)
		}
		view := app_audition_view(app)
		if len(view.message) > 0 { message = view.message }
		stale := 0 if app.state.indexing.active else app.state.indexing.stale_files
		line := f32(28 if stale > 0 else 18)
		if ui.row(ctx, key="status-line", height=line, gap=12, align=.Center, clip=true) {
			_ = ui.text(ctx, message, size=12, key="application-status", style=ui.layout_style(grow=1, height=18),
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=alicorn.style_color(ctx, .Muted_Text))
			if stale > 0 {
				if ui.button(ctx, fmt.tprintf("Update index (%d)", stale), key=alicorn.key_string("update-index"),
					height=line, variant=.Quiet) {
					send(app, Command{op="index_sounds"})
				}
			}
			// Not an error: browsing and search work without a device.
			if len(view.notice) > 0 {
				_ = ui.text(ctx, "Audio output unavailable", size=12, key="audio-notice", style=ui.layout_style(height=18),
					color=alicorn.style_color(ctx, .Muted_Text))
				_ = alicorn.tooltip(ctx, view.notice)
			}
		}
	}
}
