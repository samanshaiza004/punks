package main

import "core:fmt"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

PUNKS_ROW_SEMANTIC_NAMESPACE :: u64(0x50554E4B53524F57)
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

row_entry :: proc(app: ^App, rt: ^alicorn.Runtime, node: alicorn.Node_ID) -> (entry: Entry, found: bool) {
	key, key_ok := alicorn.node_identity_key(rt, node)
	if !key_ok { return }
	id, is_string := key.(string)
	if !is_string { return }
	for row in app.window.entries {
		if row.id == id { return row, true }
	}
	return
}

punks_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	rt := ui.runtime_of(window)
	primary := event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY
	if event.kind == .Down && event.button == alicorn.POINTER_BUTTON_SECONDARY {
		_ = open_row_menu(app, window, target, {event.x, event.y})
	}
	if event.kind == .Down {
		app.file_drag_candidate = false
		app.file_drag_candidate_node = 0
		app.file_drag_candidate_path = ""
		if primary && target != 0 {
			key, key_ok := alicorn.node_identity_key(rt, target)
			if key_ok {
				switch value in key {
				case string:
					for entry in app.window.entries {
						if entry.id == value && !entry.directory && len(entry.path) > 0 {
							app.file_drag_candidate = true
							app.file_drag_candidate_node = target
							length := copy(app.file_drag_path_bytes[:], entry.path)
							app.file_drag_candidate_path = string(app.file_drag_path_bytes[:length])
							app.file_drag_start_x, app.file_drag_start_y = event.x, event.y
							break
						}
					}
				case alicorn.UI_Unkeyed, u64, alicorn.UI_Key_Pair:
				}
			}
		}
	} else if event.kind == .Move && app.file_drag_candidate {
		captured, captured_ok := alicorn.node_info(rt, app.file_drag_candidate_node)
		if !captured_ok || !captured.captured {
			app.file_drag_candidate = false
			app.file_drag_candidate_node = 0
			app.file_drag_candidate_path = ""
		} else if abs(event.x-app.file_drag_start_x) >= 5 || abs(event.y-app.file_drag_start_y) >= 5 {
			if ui.start_file_drag(window, app.file_drag_candidate_path) {
				// OLE owns the pointer sequence until drop or cancellation. Clear
				// Alicorn's pressed state so it cannot activate the row afterwards.
				_ = alicorn.cancel_pointer_capture(rt)
				app.file_drag_candidate = false
				app.file_drag_candidate_node = 0
				app.file_drag_candidate_path = ""
				return
			}
		}
	} else if event.kind == .Up || event.kind == .Cancel {
		app.file_drag_candidate = false
		app.file_drag_candidate_node = 0
		app.file_drag_candidate_path = ""
	}
	waveform_pointer(app, rt, event, target)
}
