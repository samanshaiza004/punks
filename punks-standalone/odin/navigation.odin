package main

import "core:fmt"
import "core:unicode/utf8"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import tree_view "alicorn:kit/tree_view"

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
	// Tree rows paint nothing of their own, so a keyboard user needs a ring.
	row := alicorn.current_node_parent(ctx)
	ring := alicorn.surface_begin(ctx, .Focus, key=alicorn.key_string("folder-focus"),
		style=ui.layout_style(.Row, width=-1, height=FOLDER_ROW_HEIGHT), fill=CLEAR,
		stroke=alicorn.Paint_Stroke{color=ui.rgb(FOCUS), width=2}, stroke_placement=.Inside, label="folder focus ring")
	_ = alicorn.visual_part_attach(ctx, ring, row, alicorn.visual_part_core(.Focus_Indicator), .Owner_Focus_Visible)
	alicorn.surface_end(ctx)
	_ = alicorn.position_child(ctx, ring, alicorn.positioned(0, 0, width_mode=.Fill_Available))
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
			row_padding=7,
			row_gap=8,
			hide_disclosure=true,
			icon_proc=punks_folder_tree_icon,
			row_hook_proc=punks_folder_tree_row_hook,
		},
	)
	app.folder_node = app.folder_tree.scroll_node
	punks_folder_tree_apply_event(app, event)
}

crumb_width :: proc(name: string, scale: f32) -> f32 {
	// Sized to its name, within limits, so that short names sit together.
	return clamp(f32(utf8.rune_count_in_string(name))*7.6+12, 28, 148)*scale
}

// What the breadcrumbs take, so that the search field can have the rest.
breadcrumbs_width :: proc(app: ^App, shown: int, scale: f32) -> f32 {
	count := len(app.state.breadcrumbs)
	if count == 0 { return 230*scale }
	first := max(0, count-shown)
	width := f32(0)
	for index in first..<count {
		width += crumb_width(app.state.breadcrumbs[index], scale)+2
		if index > 0 { width += 10*scale }
	}
	if first > 0 && (count > shown+1 || shown > 1) { width += 30 }
	return width
}

render_breadcrumbs :: proc(app: ^App, ctx: ^ui.UI, shown: int) {
	count := len(app.state.breadcrumbs)
	if app.state.favorites_listed {
		_ = ui.text(ctx, "Favorites", key="location-favorites", size=SIZE_CONTROL,
			style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700})
		return
	}
	if count == 0 {
		_ = ui.text(ctx, "Choose a folder to start browsing", size=SIZE_CONTROL, color=ui.rgb(INK_2),
			style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
		return
	}
	scale := text_scale(ctx.runtime)
	crumb :: proc(app: ^App, ctx: ^ui.UI, index: int, scale: f32) {
		name := app.state.breadcrumbs[index]
		current := index == len(app.state.breadcrumbs)-1
		if index > 0 {
			_ = ui.text(ctx, "/", key=alicorn.key_u64(u64(index)+0xA000), color=ui.rgb(INK_2), font=.Monospace)
		}
		width := crumb_width(name, scale)
		if ui.button(ctx, name, key=alicorn.key_u64(u64(index)+0xB000), width=width, height=30, variant=.Quiet,
			text_style=alicorn.Text_Style{overflow=.Ellipsis, font_size=SIZE_CONTROL, font_weight=700 if current else 400},
			content_style=alicorn.button_content_style(.Start, .Center, padding_x=4, padding_y=0)) {
			send(app, Command{op="breadcrumb", index=index})
		}
	}
	// The root, an ellipsis for what is left out, and the last few.
	first := max(0, count-shown)
	if first > 0 {
		if count > shown+1 || shown > 1 {
			if ui.button(ctx, "…", key=alicorn.key_string("breadcrumb-overflow"), width=28, height=30, variant=.Quiet) {
				send(app, Command{op="breadcrumb", index=first-1})
			}
		}
	}
	for index in first..<count { crumb(app, ctx, index, scale) }
}

// toolbar_stacked is whether the toolbar needs two rows. It depends on the
// window, not on the sidebar, so that nothing jumps while that folds away.
toolbar_stacked :: proc(app: ^App, scale: f32) -> bool {
	width := f32(app.viewport_width)
	if app.viewport_width >= SIDEBAR_MIN_WINDOW { width -= SIDEBAR_WIDTH }
	return width < 560*scale
}

toolbar_height :: proc(app: ^App, rt: ^alicorn.Runtime) -> f32 {
	scale := text_scale(rt)
	height := max(32, 30*scale)
	return 2*height+14 if toolbar_stacked(app, scale) else height+16
}

render_location_toolbar :: proc(app: ^App, ctx: ^ui.UI) {
	scale := text_scale(ctx.runtime)
	height := max(32, 30*scale)
	// One row where it fits, or the location above the search.
	if !toolbar_stacked(app, scale) {
		if ui.row(ctx, key="toolbar", height=height+16, gap=8, align=.Center, clip=true, label="toolbar") {
			toolbar_inset(ctx, "toolbar-start")
			toolbar_up(app, ctx, height)
			shown := 3 if main_width(app) >= 720 else 1
			if ui.row(ctx, key="location-breadcrumbs", width=breadcrumbs_width(app, shown, scale), height=height, gap=2, align=.Center, clip=true, label="location-breadcrumbs") {
				render_breadcrumbs(app, ctx, shown)
			}
			if ui.row(ctx, key="search-toolbar", grow=1, height=height, gap=8, align=.Center, label="search-toolbar") {
				toolbar_search(app, ctx, height)
			}
			toolbar_open(app, ctx, height)
			toolbar_inset(ctx, "toolbar-end")
		}
		return
	}
	if ui.column(ctx, key="toolbar", height=2*height+14, gap=2, justify=.Center, clip=true, label="toolbar") {
		if ui.row(ctx, key="location-toolbar", height=height, gap=8, align=.Center, clip=true, label="location-toolbar") {
			toolbar_inset(ctx, "toolbar-start")
			toolbar_up(app, ctx, height)
			if ui.row(ctx, key="location-breadcrumbs", grow=1, height=height, gap=2, align=.Center, clip=true, label="location-breadcrumbs") {
				render_breadcrumbs(app, ctx, 3 if main_width(app) >= 640 else 1)
			}
			toolbar_open(app, ctx, height)
			toolbar_inset(ctx, "toolbar-end")
		}
		if ui.row(ctx, key="search-toolbar", height=height+4, gap=8, align=.Center, label="search-toolbar") {
			toolbar_inset(ctx, "search-start")
			toolbar_search(app, ctx, height)
			toolbar_inset(ctx, "search-end")
		}
	}
}

toolbar_inset :: proc(ctx: ^ui.UI, key: string) {
	_ = ui.text(ctx, "", key=key, style=ui.layout_style(width=2))
}

toolbar_up :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	if key_button(app, ctx, "Back", "navigate-back", 30, height,
		{glyph=.Back, quiet=true, disabled=!app.state.can_go_back, tip="Back (Alt+Left)"}) {
		send(app, Command{op="back"})
	}
	if key_button(app, ctx, "Forward", "navigate-forward", 30, height,
		{glyph=.Forward, quiet=true, disabled=!app.state.can_go_forward, tip="Forward (Alt+Right)"}) {
		send(app, Command{op="forward"})
	}
	if key_button(app, ctx, "Up", "navigate-up", 32, height,
		{glyph=.Up, quiet=true, disabled=!app.state.can_navigate_up, tip="Up one folder"}) {
		send(app, Command{op="up"})
	}
}

toolbar_open :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	// With no folder yet, the results area offers it instead.
	if len(app.state.breadcrumbs) == 0 { return }
	if key_button(app, ctx, "Open folder", "open-folder", 100*text_scale(ctx.runtime), height, {label="Open folder", quiet=true}) {
		open_folder(app, ui.window_of(ctx))
	}
}

toolbar_search :: proc(app: ^App, ctx: ^ui.UI, height: f32) {
	// The field and, while it is empty, what it is for, in the same cell.
	field: ui.Text_Field_Response
	columns := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	rows := [1]alicorn.Grid_Track{alicorn.grid_fixed(height)}
	if alicorn.grid_begin(ctx, alicorn.key_string("search-field"), columns[:], rows[:],
		style=ui.layout_style(height=height, grow=1, clip=true)) != 0 {
		field = ui.text_field(
			ctx,
			"Search",
			&app.search,
			key=alicorn.key_string("search"),
			style=ui.layout_style(.Row, height=height),
			label_visible=false,
		)
		_ = alicorn.grid_cell(ctx, field.node, 0, 0)
		if len(app.search.text) == 0 {
			hint := alicorn.container_begin(ctx, .Container, key="search-hint",
				style=ui.layout_style(.Row, height=height, padding=8, align=.Center, clip=true))
			_ = ui.text(ctx, "Search names", key="search-hint-text", size=SIZE_CONTROL, color=ui.rgb(INK_2),
				decorative=true, style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
			alicorn.container_end(ctx)
			_ = alicorn.grid_cell(ctx, hint, 0, 0)
		}
		alicorn.grid_end(ctx)
	}
	app.search_node = field.node
	if field.changed {
		app.pending_search = true
		app.search_due_ns = ui.monotonic_now_ns(ctx)+150_000_000
		frequent_schedule(app, ui.window_of(ctx))
	}
	if field.submitted {
		app.pending_search = false
		frequent_schedule(app, ui.window_of(ctx))
		send(app, Command{op="search", query=app.search.text})
	}
	filters_key(app, ctx, height)
	// The status line has the count too, so in a tight row the field comes first.
	scale := text_scale(ctx.runtime)
	if main_width(app) >= 680*scale || toolbar_stacked(app, scale) {
		_ = ui.text(ctx, counted(app.state.total, "result"), key="result-count", size=SIZE_META, font=.Monospace,
			color=ui.rgb(INK_2))
	}
}

clear_search :: proc(app: ^App, ctx: ^ui.UI) {
	_ = ui.text_buffer_set(&app.search, "")
	app.pending_search = false
	frequent_schedule(app, ui.window_of(ctx))
	send(app, Command{op="search", query=""})
}

render_favorites_item :: proc(app: ^App, ctx: ^ui.UI) {
	scale := text_scale(ctx.runtime)
	listed := app.state.favorites_listed
	if ui.row(ctx, key="sidebar-favorites", height=30*scale, gap=8, align=.Center, clip=true) {
		_ = alicorn.image(ctx, app.glyphs[.Star][.Play], key=alicorn.key_string("sidebar-star"), style=ui.layout_style(width=14, height=14))
		if ui.button(ctx, "Favorites", key=alicorn.key_string("show-favorites"), height=28*scale, grow=1, variant=.Quiet,
			state=ui.Button_State{selected=listed},
			text_style=alicorn.Text_Style{overflow=.Ellipsis, font_size=SIZE_FOLDER+0.5, font_weight=600},
			content_style=alicorn.button_content_style(.Start, .Center, padding_x=6, padding_y=0)) {
			send(app, Command{op="close_favorites" if listed else "show_favorites"})
		}
		_ = ui.text(ctx, fmt.tprintf("%d", app.state.favorite_count), key="sidebar-favorite-count", size=SIZE_META,
			font=.Monospace, color=ui.rgb(INK_2))
	}
}

render_sidebar :: proc(app: ^App, ctx: ^ui.UI) {
	if ui.panel(
		ctx,
		key=alicorn.key_string("library-sidebar-surface"),
		height=-1,
		grow=1,
		padding=12,
		gap=6,
		clip=true,
		fill=ui.rgb(BODY),
		label="Library",
	) {
		render_favorites_item(app, ctx)
		rule(ctx, "sidebar-favorites-rule")
		_ = panel_label(ctx, "LIBRARY", "sidebar-library-label")
		location := "No folder selected"
		if len(app.state.breadcrumbs) > 0 {
			location = app.state.breadcrumbs[len(app.state.breadcrumbs)-1]
		}
		_ = ui.text(ctx, location, key="sidebar-location", size=SIZE_FOLDER+0.5, style=ui.layout_style(width=-1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700})
		rule(ctx, "sidebar-rule", RULE)
		_ = panel_label(ctx, "FOLDERS", "sidebar-folders-label")
		if len(app.state.breadcrumbs) == 0 {
			app.folder_node = 0
			_ = ui.text(ctx, "Open a sample folder to browse its subfolders.", size=SIZE_CONTROL, color=ui.rgb(INK_2))
		} else {
			// Folder names are navigation: smaller than the results they lead to.
			scope := alicorn.style_environment_push(ctx, alicorn.Style_Environment{
				text_scale=text_scale(ctx.runtime)*SIZE_FOLDER/alicorn.DEFAULT_TEXT_SIZE,
			})
			render_folder_tree(app, ctx)
			alicorn.style_environment_pop(ctx, scope)
		}
	}
}
