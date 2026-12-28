package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import tree_view "alikit:tree_view"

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
