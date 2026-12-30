package main

import "core:fmt"
import "core:strings"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

PUNKS_ROW_SEMANTIC_NAMESPACE :: u64(0x50554E4B53524F57)
THUMBNAIL_NARROW :: 56
THUMBNAIL_LEAST :: 120
THUMBNAIL_MOST :: 480
// A very wide list: names stop here, and waveforms take the rest up to one bar
// for every level there is.
NAME_MOST :: 600
THUMBNAIL_WIDEST :: THUMBNAIL_BUCKETS*THUMBNAIL_PITCH
ROW_PADDING :: 8
ROW_GAP :: 12
INDEX_WIDTH :: 26 // a rank, where the list is ranked
LAMP_WIDTH :: 10  // only what plays, where it is not
STAR_WIDTH :: 16
// How long rows that stay take to clear the way for one that comes in.
ROW_CLEARS :: 120*time.Millisecond

// Result_Columns says what fits beside the name. Rows and headings share it.
Result_Columns :: struct {
	ranked, shape, folder, kind, size, length: bool,
	lead_width, shape_width, folder_width, format_width, size_width, length_width: f32,
}

// result_columns gives the name what the others leave, which is about a third
// of a wide list: a waveform says more than a long name does.
result_columns :: proc(app: ^App, scale: f32) -> (c: Result_Columns) {
	width := app.workspace.list/scale
	chosen := settings_now(app)
	c.ranked = app.state.similar.listed
	// Beside the map a match is its rank, name and length; the map has its shape.
	beside_map := c.ranked && app.workspace.map_fits
	// Where a match lives matters more than its format.
	found := c.ranked || len(app.state.query) > 0 || app.state.favorites_listed
	c.shape = chosen.show_waveforms && !beside_map && width >= 300
	c.folder = !beside_map && found && width >= 480
	c.kind = !beside_map && !found && width >= 620
	c.size = c.kind && chosen.show_size && width >= 700
	c.length = beside_map || width >= 300
	c.lead_width = INDEX_WIDTH*scale if c.ranked else LAMP_WIDTH
	c.format_width, c.size_width = 44*scale, 72*scale
	c.length_width = (72 if width >= 440 else 56)*scale
	rest := app.workspace.list-2*ROW_PADDING-alicorn.SCROLLBAR_THICKNESS-c.lead_width-STAR_WIDTH-2*ROW_GAP
	if c.kind { rest -= c.format_width+ROW_GAP }
	if c.size { rest -= c.size_width+ROW_GAP }
	if c.length { rest -= c.length_width+ROW_GAP }
	if c.folder { c.folder_width = clamp(rest*0.24, 96*scale, 360*scale) }
	c.shape_width = THUMBNAIL_NARROW
	if width >= 480 {
		rest -= c.folder_width
		c.shape_width = clamp(rest*0.46, THUMBNAIL_LEAST, THUMBNAIL_MOST)
		c.shape_width = f32(int(min(max(c.shape_width, rest-NAME_MOST*scale), THUMBNAIL_WIDEST)))
	}
	return
}

// after_shape is how far the waveform of a row ends before the row does.
after_shape :: proc(c: Result_Columns) -> (width: f32) {
	width = ROW_PADDING
	if c.folder { width += c.folder_width+ROW_GAP }
	if c.kind { width += c.format_width+ROW_GAP }
	if c.size { width += c.size_width+ROW_GAP }
	if c.length { width += c.length_width+ROW_GAP }
	return
}

// Shape_Spot is a place on the waveform of one row.
Shape_Spot :: struct {
	row: alicorn.Semantic_ID,
	fraction: f32,
}

// shape_at is the place on a row's waveform at x, if there is one.
shape_at :: proc(app: ^App, rt: ^alicorn.Runtime, row: alicorn.Node_ID, x: f32) -> (spot: Shape_Spot, found: bool) {
	if row == 0 { return }
	entry := row_entry(app, rt, row) or_return
	info := alicorn.node_info(rt, row) or_return
	columns := result_columns(app, text_scale(rt))
	if !columns.shape || entry.directory || entry.seconds <= 0 { return }
	end := info.bounds.x+info.bounds.w-after_shape(columns)
	if x < end-columns.shape_width || x > end { return }
	return {punks_row_semantic_id(entry.id), (x-end+columns.shape_width)/columns.shape_width}, true
}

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

// entry_folder is where a found sound lives, below the folder searched.
entry_folder :: proc(app: ^App, item: Entry) -> string {
	if app.state.similar.listed { return item.folder }
	parent := item.path[:max(0, len(item.path)-len(path_basename(item.path))-1)]
	return strings.trim_left(strings.trim_prefix(parent, app.state.directory), `/\`)
}

// folder_column names where a match lives, the folder searched included.
folder_column :: proc(app: ^App, item: Entry) -> string {
	if folder := entry_folder(app, item); len(folder) > 0 { return folder }
	return folder_label(app.state.similar.library if app.state.similar.listed else app.state.directory)
}

// cell is one column of a row or of the headings. Numbers are in the mono face,
// padded so that they align on the right.
result_cell :: proc(ctx: ^ui.UI, value, key: string, width: f32, color: alicorn.Color, font := alicorn.Font_Role.UI) {
	_ = ui.text(ctx, value, key=key, size=SIZE_META, font=font, style=ui.layout_style(width=width),
		text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=color)
}

punks_entry_button :: proc(
	ctx: ^ui.UI,
	item: Entry,
	selected: bool,
	columns: Result_Columns,
	app: ^App,
	list: alicorn.Semantic_Collection_Handle,
	position: int,
) -> bool {
	height := row_height(app)
	id, activated := alicorn.button_begin(
		ctx,
		"",
		key=alicorn.key_string(item.id),
		style=ui.layout_style(.Row, width=-1, height=height, padding=ROW_PADDING, gap=ROW_GAP, align=.Center, clip=true),
		state=alicorn.Button_State{selected=selected},
		content_style=alicorn.button_content_style(.Start, .Center, padding_x=ROW_PADDING, padding_y=0),
		variant=.Toolbar,
	)
	if id == 0 {
		return false
	}
	// The rows that stay move first, so that none passes over a name coming in.
	_ = ui.motion_presence(ctx, id, delay=ROW_CLEARS)
	states: alicorn.Semantic_States
	if selected { states = alicorn.semantic_states_add(states, .Selected) }
	_ = alicorn.semantic_collection_item(ctx, list, u64(position), alicorn.Semantic_Node_Description{
		id=punks_row_semantic_id(item.id), role=.List_Box_Option, label=item.name,
		description="Favorite" if item.favorite else "",
		states=states, actions=alicorn.semantic_actions_add({}, .Press),
	})
	_ = alicorn.tooltip(ctx, item.name)

	if selected || app.map_hover == position && app.state.similar.listed {
		edge := ui.box(ctx, key="entry-edge", width=3, height=height, fill=ui.rgb(PLAY if selected else HOVER))
		_ = alicorn.position_child(ctx, edge, alicorn.positioned(-ROW_PADDING, -ROW_PADDING))
	}
	ink := ui.rgb(FOCUS if selected else INK)
	quiet := ui.rgb(INK_2)
	status := app.state.playback.status
	heard := (status == "playing" || status == "paused") && app.state.playback.file == item.path
	if ui.row(ctx, key="entry-lead", width=columns.lead_width, height=16, align=.Center, justify=.End) {
		if heard {
			// Solid while it plays, hollow while paused.
			lamp := ui.rgb(PLAY)
			_ = ui.box(ctx, key="entry-lamp", size=10, radius=5, fill=lamp if status == "playing" else CLEAR, stroke=ui.border(2, lamp))
		} else if columns.ranked {
			_ = ui.text(ctx, fmt.tprintf("%d", position+1), key="entry-index", size=SIZE_LABEL, font=.Monospace, color=quiet)
		}
	}
	if item.directory {
		_ = ui.icon(ctx, .Folder_Closed, key=alicorn.key_string("entry-icon"), size=STAR_WIDTH)
	} else {
		// punks_pointer takes the press: a button here would add a stop for the
		// Tab key to every row. F does the same from the keyboard.
		glyph := Glyph.Star if item.favorite else .Star_Outline
		_ = alicorn.image(ctx, app.glyphs[glyph][.Play if item.favorite else .Off], key=alicorn.key_string("entry-star"),
			style=ui.layout_style(width=STAR_WIDTH, height=STAR_WIDTH))
	}
	_ = ui.text(ctx, item.name, key="entry-name", size=SIZE_ROW,
		style=ui.layout_style(width=-1, grow=1),
		text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=600 if selected else 400}, color=ink)
	if columns.shape {
		played, pointed := f32(-1), f32(-1)
		if heard && item.seconds > 0 { played = clamp(f32(app.state.playback.position/item.seconds), 0, 1) }
		if app.shape_hover.row == punks_row_semantic_id(item.id) { pointed = app.shape_hover.fraction }
		render_thumbnail(ctx, item, columns.shape_width, height-8, played, pointed)
	}
	if columns.folder { result_cell(ctx, folder_column(app, item), "entry-folder", columns.folder_width, quiet) }
	if columns.kind {
		result_cell(ctx, "folder" if item.directory else item.format, "entry-format", columns.format_width, quiet, .Monospace)
	}
	if columns.size {
		result_cell(ctx, "" if item.directory else format_bytes(item.size), "entry-size", columns.size_width, quiet, .Monospace)
	}
	if columns.length {
		// A similar sound's length is that of its sounding part.
		seconds := item.active_ms/1000 if app.state.similar.listed else item.seconds
		result_cell(ctx, fmt.tprintf("%7s", format_length(seconds)), "entry-duration", columns.length_width, ink, .Monospace)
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
	columns := result_columns(app, text_scale(ctx.runtime))
	if ui.panel(ctx, key=alicorn.key_string("results-surface"), height=-1, grow=1, clip=true,
		fill=ui.rgb(PAPER), label="Audio files") {
		empty := app.state.total == 0 && !app.state.searching
		if !empty {
			render_result_headings(app, ctx, columns)
			focused := app.list_node != 0 && ctx.runtime.focus_visible && alicorn.focused_node(ctx.runtime) == app.list_node
			rule(ctx, "results-heading-rule", FOCUS if focused else RULE)
		}
		ring := alicorn.style_environment_push(ctx, alicorn.Style_Environment{theme=app.theme if empty else app.list_theme})
		defer alicorn.style_environment_pop(ctx, ring)
		if empty {
			render_empty_results(app, ctx)
		} else if list, opened := ui.virtual_list(
			ctx,
			app.state.total,
			row_height(app),
			key=alicorn.key_string("audio-results"),
			grow=1,
			label="Audio results",
			focusable=true,
			restore=app.list_restore,
		); opened {
			app.list_node = list.scroll.id
			first, last := list.first, list.last
			rows := results_list(app, ctx, list.scroll.id, first, last)
			// A sound keeps its row while its rank changes, so it can be followed.
			_ = ui.motion_continuity(ctx, list.content, .Slide)
			if app.similar_shown != app.state.similar.listed { _ = ui.motion_cut(ctx, list.content) }
			app.similar_shown = app.state.similar.listed
			colors := alicorn.style_environment_push(ctx, alicorn.Style_Environment{theme=app.row_theme})
			for position := first; position < last; position += 1 {
				local := position-app.window.offset
				if local >= 0 && local < len(app.window.entries) &&
					app.window.listing_revision == app.state.listing_revision {
					row := app.window.entries[local]
					if punks_entry_button(ctx, row, i64(position) == app.state.selected_index, columns, app, rows, position) {
						op := "select"
						if row.directory {
							op = "enter"
						}
						// A press on the waveform starts from there.
						pressed := app.shape_press.row == punks_row_semantic_id(row.id)
						seconds := f64(app.shape_press.fraction)*row.seconds if pressed else 0
						app.shape_press = {}
						send(app, Command{
							op=op,
							id=row.id,
							index=row.index,
							listing_revision=app.state.listing_revision,
							audition=!row.directory && (pressed || settings_now(app).preview_on_click),
							seconds=seconds,
						})
					}
				} else {
					_ = ui.text(ctx, "Loading…", key=alicorn.key_u64(u64(position)), style=ui.layout_style(height=row_height(app)), color=ui.rgb(INK_2))
				}
			}
			alicorn.style_environment_pop(ctx, colors)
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

render_empty_results :: proc(app: ^App, ctx: ^ui.UI) {
	first := len(app.state.breadcrumbs) == 0
	searched := len(app.state.query) > 0 && !app.state.similar.listed && !app.state.favorites_listed
	message := "Open a folder of samples to hear and search them."
	if !first { message = "No audio files here" }
	if searched { message = fmt.tprintf("No names match \"%s\"", app.state.query) }
	if app.state.favorites_listed { message = "No favorites yet. Press F, or the star in a row, to keep a sound here." }
	narrowed := filtering(app) && !app.state.similar.listed
	if narrowed {
		message = "No sounds match the filters"
		if searched { message = fmt.tprintf("No names match \"%s\" with these filters", app.state.query) }
		if app.state.filter.total > 0 { message = "Reading lengths…" }
	}
	if app.state.similar.listed { message = "No similar sounds here" }
	scale := text_scale(ctx.runtime)
	if ui.column(ctx, key="results-empty", height=-1, grow=1, padding=16, gap=12, align=.Center, justify=.Center, clip=true) {
		_ = ui.text(ctx, message, key="results-empty-message", size=SIZE_ROW, color=ui.rgb(INK_2),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		if first && key_button(app, ctx, "Open folder", "open-folder", 132*scale, 36*scale, {label="Open folder", held=true}) {
			open_folder(app, ui.window_of(ctx))
		}
		if searched && key_button(app, ctx, "Clear search", "clear-search", 132*scale, 32*scale, {label="Clear search"}) {
			clear_search(app, ctx)
		}
		if narrowed && key_button(app, ctx, "Clear filters", "clear-filters", 132*scale, 32*scale, {label="Clear filters"}) {
			filter_send(app, ctx, nil, 0, 0)
		}
	}
}

render_result_headings :: proc(app: ^App, ctx: ^ui.UI, columns: Result_Columns) {
	if ui.row(ctx, key="results-column-headings", height=24*text_scale(ctx.runtime), padding=ROW_PADDING, gap=ROW_GAP,
		align=.Center, clip=true, label="results-column-headings") {
		heading :: proc(ctx: ^ui.UI, value, key: string, width: f32) {
			_ = panel_label(ctx, value, key, ui.layout_style(width=width))
		}
		if ui.row(ctx, key="results-heading-lead", width=columns.lead_width, height=16*text_scale(ctx.runtime), align=.Center, justify=.End) {
			if columns.ranked { _ = panel_label(ctx, "#", "results-heading-index") }
		}
		_ = ui.text(ctx, "", key="results-heading-star", style=ui.layout_style(width=STAR_WIDTH))
		_ = panel_label(ctx, "NAME", "results-heading-name", ui.layout_style(grow=1))
		if columns.shape { heading(ctx, "WAVEFORM" if columns.shape_width >= 80 else "WAVE", "results-heading-shape", columns.shape_width) }
		if columns.folder { heading(ctx, "FOLDER", "results-heading-folder", columns.folder_width) }
		if columns.kind {
			heading(ctx, "TYPE", "results-heading-format", columns.format_width)
		}
		if columns.size { heading(ctx, "SIZE", "results-heading-size", columns.size_width) }
		if columns.length { heading(ctx, " LENGTH", "results-heading-length", columns.length_width) }
		// The rows give up this much to the scrollbar; the row gap is part of it.
		if app.list_scrollbar {
			_ = ui.text(ctx, "", key="results-heading-scrollbar", style=ui.layout_style(width=max(0, alicorn.SCROLLBAR_THICKNESS-ROW_GAP)))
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

// star_at is the sound whose star is at x in the row pressed.
star_at :: proc(app: ^App, rt: ^alicorn.Runtime, row: alicorn.Node_ID, x: f32) -> (entry: Entry, found: bool) {
	if row == 0 { return }
	entry = row_entry(app, rt, row) or_return
	info := alicorn.node_info(rt, row) or_return
	from := info.bounds.x+ROW_PADDING+result_columns(app, text_scale(rt)).lead_width+ROW_GAP/2
	return entry, !entry.directory && x >= from && x < from+STAR_WIDTH+ROW_GAP
}

punks_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	rt := ui.runtime_of(window)
	primary := event.button == 0 || event.button == alicorn.POINTER_BUTTON_PRIMARY
	if event.kind == .Down && event.button == alicorn.POINTER_BUTTON_SECONDARY {
		_ = open_row_menu(app, window, target, {event.x, event.y})
	}
	settings_pointer(app, window, event, target)
	if event.kind == .Move {
		spot, _ := shape_at(app, rt, target, event.x)
		if spot != app.shape_hover {
			app.shape_hover = spot
			ui.invalidate(window, "another place on a waveform is under the pointer")
		}
	}
	if event.kind == .Down {
		app.shape_press = {}
		if primary { app.shape_press, _ = shape_at(app, rt, target, event.x) }
		app.file_drag_candidate = false
		app.file_drag_candidate_node = 0
		app.file_drag_candidate_path = ""
		if primary {
			if entry, starred := star_at(app, rt, target, event.x); starred {
				send(app, Command{op="favorite", path=entry.path, after=!entry.favorite})
				// The press was the star's, not the row's.
				_ = alicorn.cancel_pointer_capture(rt)
				return
			}
		}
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
	map_pointer(app, window, event, target)
}
