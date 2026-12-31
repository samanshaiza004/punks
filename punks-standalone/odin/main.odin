package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"
import arena "core:mem/virtual"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"
import ui_webgpu "alicorn:ui/webgpu"
import "alicorn:testui/capture"
import capture_webgpu "alicorn:testui/capture/webgpu"
import nf "alicorn:kit/number_field"
import tree_view "alicorn:kit/tree_view"

PUNKS_TAB_SEMANTIC_NAMESPACE :: u64(0x50554E4B53544142)
PUNKS_TAB_DRAG_TYPE :: alicorn.Drag_Type(0x50554E4B)

App :: struct {
	session: rawptr,
	transport: rawptr,
	api: ^Caliber_API,
	worker: ^thread.Thread,
	waker: ui.Application_Waker,
	search: ui.Text_Buffer,
	theme, list_theme, lens_theme: alicorn.Style_Theme_ID,
	glyphs: [Glyph][Glyph_Ink]alicorn.Image_Handle,
	title_bar_lit: bool,
	viewport_width: int,
	search_node: alicorn.Node_ID,
	list_node: alicorn.Node_ID,
	folder_node: alicorn.Node_ID,
	folder_tree: tree_view.State,
	folder_tree_revision: u64,
	state: State,
	waveform: Waveform_Window,
	waveform_view: Waveform_View,
	waveform_memory: [2]arena.Arena,
	waveform_slot: int,
	reference: Waveform_Window,
	reference_memory: [2]arena.Arena,
	reference_slot: int,
	sound_map: Sound_Map,
	map_memory: [2]arena.Arena,
	map_slot: int,
	map_hover: int, // the match to show as pointed at, or -1; see map_hover_follow
	map_hover_row: int, // its row, or -1
	map_pulsed: u64, // the reference that the map last showed being searched for
	row_hover: int, // the match whose row is under the pointer, or -1
	candidate: Candidate,
	workspace: Workspace,
	// The tab last described. Another one is a cut, not a change of this one.
	tab_shown: u64,
	// Whether the rows last described were similar sounds, which are another list.
	similar_shown: bool,
	search_due_ns, time_due_ns, time_now_ns: u64,
	// By how much the engine's clock is ahead of the runtime's. Everything between
	// two publications is told by the runtime's, so describing twice says the same.
	clock_ahead_ns: i64,
	rt: ^alicorn.Runtime,
	volume_field: nf.State,
	range_fields: [2]nf.State,
	menu_path: string,
	menu_favorite: bool,
	menu_axis: int, // 1 or 2 while the menu is for an axis of the map, or MENU_LENS
	bindings: [20]alicorn.Command_Binding,
	// Where the library was when similar sounds covered it: its tab, how far it
	// was scrolled, and the row that had the keyboard.
	browse_tab: u64,
	browse_offset: f32,
	browse_row: string,
	browse_return: bool, // give that row the keyboard once it is there again
	list_restore: alicorn.Scroll_Restore_Request,
	// What the last press of Find similar asked for, until the backend answers.
	explore_wanted: bool,
	explore_request: u64,
	map_view: Map_View,
	map_scale: f32, // of its text when it was last described
	map_axes: Maybe([2]Map_Axis), // none until chosen
	map_spread: Map_Spread,
	picking: Picking,
	lens: Lens_View,
	// The place on a row's waveform under the pointer, or pressed.
	shape_hover, shape_press: Shape_Spot,
	settings_open, settings_focus, motion_reduced: bool,
	settings_unreadable: bool, // the drawer lists the files that could not be read
	// Whether the window is above others now, and whether that was last refused.
	pinned, pin_refused: bool,
	settings_left: f32,
	settings_scrim: alicorn.Node_ID,
	settings_sent: Settings,
	settings_request: u64,
	filters_open: bool,
	window: Entry_Window,
	folders: Folder_Window,
	revision: u64,
	state_memory: [2]arena.Arena,
	entry_memory: [2]arena.Arena,
	state_slot: int,
	entry_slot: int,
	error: string,
	read_error: string,
	list_scrollbar: bool,
	tab_drag_source_id: u64,
	tab_drag_target_id: u64,
	tab_drag_position: alicorn.Drop_Position,
	tab_motion_reset_pending: bool,
	tab_motion_reset_snap: bool,
	tab_reorder_motion_signature: u64,
	initial_path: string,
	dialog_initial_mode: string,
	next_diagnostic_request_id: u64,
	directory_request_id: u64,
	directory_request_reported: bool,
	no_audio: bool,
	search_delay: f64, // seconds that searches by sound are held up, to look at that
	no_settings: bool,
	trace: bool,
	pending_search: bool,
	keyboard_selection: bool,
	requested_revision: u64,
	requested_offset: int,
	requested_folder_revision: u64,
	requested_folder_offset: int,
	builds: u64,
	status_indicator_initialized: bool,
	file_drag_problem: string, // what became of the last file dragged out; see drag_out
	smoke: bool,
	smoke_audio: bool,
	smoke_stage: int,
	smoke_complete: bool,
	idle_builds: u64,
	idle_revision: u64,
	measure: Playback_Measure,
}

send :: proc(app: ^App, command: Command) {
	if app.session == nil {
		return
	}

	c := command
	c.v = 1
	if c.op == "find_similar" { c.seconds = app.search_delay }
	if c.tab_id == 0 {
		c.tab_id = app.state.active_tab
	}
	// All UI commands use one monotonic request sequence so a later command
	// cannot hide a pending seek acknowledgement with the default ID zero.
	if c.request_id == 0 {
		app.next_diagnostic_request_id += 1
		c.request_id = app.next_diagnostic_request_id
	} else if c.request_id > app.next_diagnostic_request_id {
		app.next_diagnostic_request_id = c.request_id
	}
	is_directory_open := c.op == "open"
	if is_directory_open {
		app.directory_request_id = c.request_id
		app.directory_request_reported = false
	}
	bytes, err := json.marshal(c, allocator=context.temp_allocator)
	if err != nil {
		app.error = "Could not encode command"
		if is_directory_open {
			trace_event(app, "directory.open.command.encode_failed", c.request_id)
		}
		return
	}

	if is_directory_open {
		trace_event(app, "directory.open.command.begin", c.request_id)
		trace_event(app, "directory.enumeration.started", c.request_id)
	}
	status := punks_dispatch(app.session, raw_data(bytes), uintptr(len(bytes)))
	if status != OK {
		app.error = "Backend command was rejected; try again"
		if is_directory_open {
			trace_event(app, "directory.open.command.rejected", c.request_id)
		}
	} else {
		if is_directory_open { trace_event(app, "directory.open.command.submitted", c.request_id) }
		// Window requests are the list's own, not the person moving on.
		if c.op != "window" && c.op != "folder_window" { app.error = "" }
	}
}

read_state :: proc(app: ^App) -> bool {
	for _ in 0..<3 {
		publication: Publication
		if app.api.read_state(app.transport, &publication) != OK {
			return false
		}
		if publication.revision == app.revision {
			app.api.release_state(&publication)
			return false
		}
		if publication.schema != 1 || publication.len > 64*1024 {
			app.api.release_state(&publication)
			app.read_error = "Unsupported backend state"
			return false
		}

		state_slot := 1 - app.state_slot
		arena.arena_free_all(&app.state_memory[state_slot])
		state_allocator := arena.arena_allocator(&app.state_memory[state_slot])
		next_state: State
		err := json.unmarshal(publication.data[:int(publication.len)], &next_state, allocator=state_allocator)
		if err != nil || next_state.v != 1 || !next_state.ready {
			app.api.release_state(&publication)
			app.read_error = "Backend state could not be decoded"
			return false
		}

		changed_resource := next_state.entries != app.state.entries ||
			next_state.folders != app.state.folders
		next_window := app.window
		next_waveform := app.waveform
		waveform_slot := app.waveform_slot
		waveform_axis_changed, waveform_file_changed := false, false
		if next_state.waveform != app.state.waveform {
			view: Resource_View
			if app.api.map_resource(app.transport, next_state.waveform.id, next_state.waveform.generation, &view) != OK {
				app.api.release_state(&publication)
				continue
			}
			waveform_slot = 1-app.waveform_slot
			arena.arena_free_all(&app.waveform_memory[waveform_slot])
			valid := view.len <= 1024*1024
			if valid {
				err = json.unmarshal(view.data[:int(view.len)], &next_waveform,
					allocator=arena.arena_allocator(&app.waveform_memory[waveform_slot]))
				valid = err == nil && next_waveform.v == 1 && next_waveform.analysis_version == 4 &&
					next_waveform.channel_policy == "combined_envelope" && len(next_waveform.peaks) <= 65_536 &&
					next_waveform.peak_resolution == u32(len(next_waveform.peaks)) &&
					next_waveform.file == next_state.waveform_file && next_waveform.start == next_state.waveform_start &&
					next_waveform.duration == next_state.waveform_duration && next_waveform.duration >= 0
			}
			app.api.release_resource_view(&view)
			if !valid {
				app.api.release_state(&publication)
				app.read_error = "Waveform resource failed validation"
				return false
			}
			waveform_file_changed = next_waveform.file != app.waveform.file
			waveform_axis_changed = next_waveform.file != app.waveform.file ||
				next_waveform.start != app.waveform.start || next_waveform.duration != app.waveform.duration
		}
		next_reference := app.reference
		reference_slot := app.reference_slot
		if next_state.similar.waveform != app.state.similar.waveform {
			next_reference = {}
			if next_state.similar.waveform.id != 0 {
				view: Resource_View
				if app.api.map_resource(app.transport, next_state.similar.waveform.id, next_state.similar.waveform.generation, &view) != OK {
					app.api.release_state(&publication)
					continue
				}
				reference_slot = 1-app.reference_slot
				arena.arena_free_all(&app.reference_memory[reference_slot])
				valid := view.len <= 1024*1024
				if valid {
					err = json.unmarshal(view.data[:int(view.len)], &next_reference,
						allocator=arena.arena_allocator(&app.reference_memory[reference_slot]))
					valid = err == nil && next_reference.v == 1 && next_reference.file == next_state.similar.reference
				}
				app.api.release_resource_view(&view)
				if !valid {
					app.api.release_state(&publication)
					app.read_error = "Reference waveform failed validation"
					return false
				}
			}
		}
		next_map := app.sound_map
		map_slot := app.map_slot
		if next_state.similar.map_ != app.state.similar.map_ {
			next_map = {}
			if next_state.similar.map_.id != 0 {
				view: Resource_View
				if app.api.map_resource(app.transport, next_state.similar.map_.id, next_state.similar.map_.generation, &view) != OK {
					app.api.release_state(&publication)
					continue
				}
				map_slot = 1-app.map_slot
				arena.arena_free_all(&app.map_memory[map_slot])
				valid := view.len <= 1024*1024
				if valid {
					err = json.unmarshal(view.data[:int(view.len)], &next_map,
						allocator=arena.arena_allocator(&app.map_memory[map_slot]))
					valid = err == nil && next_map.v == 1
				}
				app.api.release_resource_view(&view)
				if !valid {
					app.api.release_state(&publication)
					app.read_error = "Sound map failed validation"
					return false
				}
			}
		}
		next_folders := app.folders
		entry_slot := app.entry_slot
		if changed_resource {
			view: Resource_View
			status := app.api.map_resource(
				app.transport,
			next_state.entries.id,
			next_state.entries.generation,
				&view,
			)
			if status != OK {
				app.api.release_state(&publication)
				continue
			}
			if view.len > 1024*1024 {
				app.api.release_resource_view(&view)
				app.api.release_state(&publication)
				app.read_error = "Entry resource exceeds protocol limit"
				return false
			}

			entry_slot = 1 - app.entry_slot
			arena.arena_free_all(&app.entry_memory[entry_slot])
			entry_allocator := arena.arena_allocator(&app.entry_memory[entry_slot])
			err = json.unmarshal(view.data[:int(view.len)], &next_window, allocator=entry_allocator)
			app.api.release_resource_view(&view)
			if err != nil ||
				next_window.v != 1 ||
				next_window.listing_revision != next_state.listing_revision ||
				next_window.offset != next_state.offset ||
				len(next_window.entries) > 128 {
				app.api.release_state(&publication)
				app.read_error = "Entry window failed revision validation"
				return false
			}

			folder_view: Resource_View
			status = app.api.map_resource(
				app.transport,
				next_state.folders.id,
				next_state.folders.generation,
				&folder_view,
			)
			if status != OK {
				app.api.release_state(&publication)
				continue
			}
			if folder_view.len > 1024*1024 {
				app.api.release_resource_view(&folder_view)
				app.api.release_state(&publication)
				app.read_error = "Folder resource exceeds protocol limit"
				return false
			}
			err = json.unmarshal(
				folder_view.data[:int(folder_view.len)],
				&next_folders,
				allocator=entry_allocator,
			)
			app.api.release_resource_view(&folder_view)
			if err != nil ||
				next_folders.v != 1 ||
				next_folders.listing_revision != next_state.listing_revision ||
				next_folders.offset != next_state.folder_offset ||
				len(next_folders.entries) > 128 {
				app.api.release_state(&publication)
				app.read_error = "Folder window failed revision validation"
				return false
			}
		}

		if next_state.active_tab != app.state.active_tab ||
			(next_state.query != app.state.query && !app.pending_search) {
			_ = ui.text_buffer_set(&app.search, next_state.query)
			app.pending_search = false
			app.requested_revision = 0
			app.requested_folder_revision = 0
		}
		app.revision = publication.revision
		app.api.release_state(&publication)
		if app.directory_request_id != 0 &&
			next_state.last_request_id == app.directory_request_id &&
			!app.directory_request_reported {
			if len(next_state.error) > 0 {
				trace_event(app, "directory.enumeration.failed", app.directory_request_id)
				app.directory_request_reported = true
			} else if !next_state.scanning {
				trace_event(app, "directory.enumeration.completed", app.directory_request_id)
				app.directory_request_reported = true
			}
		}
		if next_state.waveform != app.state.waveform {
			app.waveform_view.pending = false
			app.waveform_view.dragging = false
			app.waveform_view.sent = false
		} else if next_state.last_request_id >= app.waveform_view.request_id &&
			next_state.playback.status != "loading" && !app.waveform_view.dragging {
			app.waveform_view.pending = false
		}
		app.read_error = ""
		app.state = next_state
		app.waveform = next_waveform
		app.waveform_slot = waveform_slot
		if waveform_axis_changed { wave_view_start(app, waveform_file_changed) }
		app.reference = next_reference
		app.reference_slot = reference_slot
		app.sound_map = next_map
		app.map_slot = map_slot
		app.window = next_window
		app.folders = next_folders
		app.state_slot = state_slot
		app.entry_slot = entry_slot
		return true
	}
	return false
}

wait_backend :: proc(data: rawptr) {
	app := cast(^App)data
	sequence: u64 = 0
	for {
		status := app.api.wait_wake(app.transport, sequence, &sequence)
		if status == STOPPED {
			return
		}
		if status != OK {
			return
		}
		ui.wake(app.waker)
	}
}

start :: proc(app: ^App, window: ui.Application_Context) {
	app.waker = ui.waker(window)
	app.api = caliber_get_api(1)
	if app.api == nil ||
		app.api.abi_version != 1 ||
		app.api.struct_size < u32(size_of(Caliber_API)) {
		app.error = "Incompatible Caliber ABI"
		return
	}

	flags: u32 = 0
	if app.no_audio {
		flags |= 1
	}
	if app.smoke || app.no_settings {
		flags |= 2
	}
	status := punks_create(1, flags, &app.session, &app.transport)
	if status != OK {
		app.error = "Could not start Punks backend"
		return
	}

	app.worker = thread.create_and_start_with_data(app, wait_backend, name="punks-caliber-wait")
	if app.worker == nil {
		app.error = "Could not start backend wake waiter"
		return
	}
	if len(app.initial_path) > 0 {
		send(app, Command{op="open", path=app.initial_path})
	}
	if app.smoke {
		_ = ui.schedule_after(window, .Opportunistic, 40_000_000_000 if app.measure.wanted else 10_000_000_000)
	}
}

stop :: proc(app: ^App) {
	if app.session != nil {
		_ = punks_stop(app.session)
	}
	if app.worker != nil {
		thread.join(app.worker)
		thread.destroy(app.worker)
		app.worker = nil
	}
	if app.session != nil {
		_ = punks_destroy(app.session)
		app.session = nil
		app.transport = nil
	}
	if app.smoke && !app.measure.wanted {
		fmt.println(
			"punks_smoke",
			"complete",
			app.smoke_complete,
			"audio",
			app.smoke_audio,
			"builds",
			app.builds,
			"idle_builds",
			app.idle_builds,
			"revision",
			app.revision,
			"idle_revision",
			app.idle_revision,
		)
		if !app.smoke_complete {
			fmt.eprintln(
				"Punks vertical slice did not complete",
				"stage",
				app.smoke_stage,
				"listing_revision",
				app.state.listing_revision,
				"resource_revision",
				app.window.listing_revision,
				"command_sequence",
				app.state.command_sequence,
				"request_id",
				app.state.last_request_id,
				"playback",
				app.state.playback.status,
				"position",
				waveform_position(app),
				"selected",
				app.state.selected.name,
				"backend_error",
				app.state.error,
				"audio_error",
				app.state.audio_error,
				"ui_error",
				app.error,
			)
			os.exit(1)
		}
	}
}

// trace_event leaves a path-free breadcrumb for diagnosing folder opening.
trace_event :: proc(app: ^App, event: string, request_id: u64) {
	if app.trace { fmt.eprintln("punks_event", event, "request_id", request_id) }
}

open_folder :: proc(app: ^App, window: ui.Application_Context) {
	app.next_diagnostic_request_id += 1
	request_id := app.next_diagnostic_request_id
	trace_event(app, "directory.open.requested", request_id)
	app.error = ""
	initial_location := dialog_initial_location_for_mode(app.dialog_initial_mode, app.state.directory)
	if !ui.open_file_dialog(
		window,
		ui.UI_File_Dialog_Request{
			id=ui.UI_Dialog_ID(request_id),
			kind=.Open_Folder,
			title="Open samples folder",
			initial_location=initial_location,
		},
	) {
		app.error = "Folder dialog is unavailable"
		trace_event(app, "directory.open.dialog_rejected", request_id)
	}
}

file_drop :: proc(app: ^App, _window: ui.Application_Context, path: string) {
	if len(path) == 0 || len(path) > 4096 {
		app.error = "Dropped file path is invalid or too long"
		return
	}
	app.error = ""
	send(app, Command{op="play_file", path=path})
	if len(app.state.directory) > 0 { find_similar(app, path) }
}

dialog_initial_location_for_mode :: proc(mode, current_directory: string) -> string {
	switch mode {
	case "none":
		return ""
	case "extended":
		if len(current_directory) >= 2 && current_directory[1] == ':' && !strings.has_prefix(current_directory, `\\?\`) {
			return fmt.tprintf(`\\?\%s`, current_directory)
		}
		if len(current_directory) >= 2 && current_directory[0] == '\\' && current_directory[1] == '\\' && !strings.has_prefix(current_directory, `\\?\`) {
			return fmt.tprintf(`\\?\UNC\%s`, current_directory[2:])
		}
	}
	return current_directory
}

dialog :: proc(app: ^App, _window: ui.Application_Context, result: ^ui.UI_File_Dialog_Result) {
	switch result.status {
	case .Accepted:
		trace_event(app, "directory.open.dialog_accepted", u64(result.id))
	case .Cancelled:
		trace_event(app, "directory.open.dialog_cancelled", u64(result.id))
	case .Error:
		trace_event(app, "directory.open.dialog_error", u64(result.id))
	}
	if result.status == .Accepted && len(result.paths) > 0 {
		send(app, Command{op="open", path=result.paths[0], request_id=u64(result.id)})
		_ = ui.text_buffer_set(&app.search, "")
	}
	if result.status == .Error {
		app.error = "Folder dialog failed"
	}
}

smoke_advance :: proc(app: ^App, window: ui.Application_Context) {
	if !app.smoke {
		return
	}
	if app.measure.wanted { measure_advance(app, window); return }

	switch app.smoke_stage {
	case 0:
		if app.state.ready && app.state.total > 0 && len(app.window.entries) > 0 {
			for row in app.window.entries {
				if !row.directory {
					send(
						app,
						Command{
							op="select",
							id=row.id,
							index=row.index,
							listing_revision=app.state.listing_revision,
							audition=true,
						},
					)
					app.smoke_stage = 1
					break
				}
			}
		}
	case 1:
		if len(app.state.selected.id) > 0 &&
			(!app.smoke_audio || app.state.playback.status == "playing") {
			if app.smoke_audio {
				app.smoke_stage = 2
			} else {
				send(app, Command{op="stop"})
				app.smoke_stage = 3
			}
		}
	case 2:
		// Longer than it goes on without word from the device.
		if waveform_position(app) > 0.06 {
			send(app, Command{op="stop"})
			app.smoke_stage = 3
		}
	case 3:
		if app.state.playback.status == "idle" {
			send(app, Command{op="search", query=app.state.selected.name})
			app.smoke_stage = 4
		}
	case 4:
		if !app.state.searching && len(app.state.query) > 0 && app.state.total > 0 {
			app.smoke_stage = 5
			_ = ui.schedule_after(window, .Opportunistic, 500_000_000)
		}
	}
}

wake :: proc(app: ^App, window: ui.Application_Context) {
	listing, listed, tab := app.state.listing_revision, app.state.similar.listed, app.state.active_tab
	rt := ui.runtime_of(window)
	reference := strings.clone(app.state.similar.reference, context.temp_allocator)
	// Its row is not there any more once the results have replaced it.
	focused_row := ""
	if !listed {
		if row, found := row_entry(app, rt, alicorn.focused_node(rt)); found { focused_row = strings.clone(row.id, context.temp_allocator) }
	}
	before := app.state.similar
	before_part := strings.clone(before.part, context.temp_allocator)
	was_ready := before.status == "ready"
	if read_state(app) {
		app.time_now_ns = alicorn.runtime_monotonic_now_ns(rt)
		app.clock_ahead_ns = punks_clock_ns()-i64(app.time_now_ns)
		candidate_follow(app)
		same_tab := tab == app.state.active_tab
		if app.state.similar.listed && (!listed || app.state.listing_revision != listing) {
			// Results start at the closest sound; closing them returns to here.
			app.map_spread = {}
			// Another search starts with all of its map. Another ranking of this one
			// leaves the map where the person moved it.
			if !listed || !same_tab || app.state.similar.reference != reference || before.found == 0 { map_fit(app) }
			if !listed && same_tab {
				app.browse_tab = tab
				app.browse_offset = alicorn.scroll_region_offset(rt, app.list_node)
				delete(app.browse_row)
				app.browse_row = strings.clone(focused_row)
				// Unless the key that asked is still there, to ask the other way,
				// Space and the arrows should audition results.
				deck_key, _ := alicorn.node_by_key(rt, alicorn.key_string("audition-find-similar"), .Button)
				if alicorn.focused_node(rt) != deck_key || deck_key == 0 { _ = alicorn.focus(rt, app.list_node) }
			}
			// A lens, or measurements that were missing, move the rows and not the view: who
			// leans the matches looks at the best of them, not at the one chosen before.
			now := app.state.similar
			same := listed && same_tab && was_ready && now.reference == reference && now.part == before_part && now.picked == before.picked
			if !same { list_scroll_to(app, max(0, f32(app.state.selected_index-4)*row_height(app))) }
		} else if listed && !app.state.similar.listed && same_tab && app.browse_tab == tab {
			// The list may be far longer than the matches were, so it is asked for
			// this place when it is described, not now.
			list_scroll_to(app, app.browse_offset)
			app.browse_return = len(app.browse_row) > 0 && alicorn.focused_node(rt) == app.list_node
		}
		if app.keyboard_selection && app.state.selected_index >= 0 {
			offset := max(0, f32(app.state.selected_index-4)*row_height(app))
			if app.state.listing_revision != listing { list_scroll_to(app, offset) } else { _ = alicorn.scroll_region_set_offset(rt, app.list_node, offset) }
			app.keyboard_selection = false
		}
		smoke_advance(app, window)
	}
}

list_scroll_to :: proc(app: ^App, offset: f32) {
	app.list_restore = {token=app.list_restore.token+1, offset_y=offset}
}

scheduled :: proc(app: ^App, window: ui.Application_Context, class: ui.Scheduled_Wake_Class) {
	if class == .Frequent {
		frequent_due(app, window)
		if app.smoke { smoke_advance(app, window) }
	}
	if class == .Opportunistic && app.smoke_stage == 5 {
		// The host describes once for this timer. After that, a second quiet
		// interval must pass without any description or publication.
		app.smoke_stage = 6
		app.idle_builds = app.builds+1
		app.idle_revision = app.revision
		_ = ui.schedule_after(window, .Opportunistic, 500_000_000)
	} else if class == .Opportunistic && app.smoke_stage == 6 {
		app.smoke_complete =
			app.state.playback.status == "idle" &&
			app.revision == app.idle_revision &&
			app.builds == app.idle_builds
		ui.quit(window)
	} else if class == .Opportunistic && app.smoke {
		ui.quit(window)
	}
}

keys :: proc(app: ^App, window: ui.Application_Context, key: alicorn.Application_Key) -> bool {
	rt := ui.runtime_of(window)
	if app.folder_node != 0 && alicorn.focused_node(rt) == app.folder_node {
		// The tree handles its own navigation keys.
		#partial switch key {
		case .Up, .Down, .Return:
			return false
		}
	}
	if focused := alicorn.focused_node(rt); focused != 0 && focused == map_node(rt) {
		// On the map the arrows go to the sound that lies that way.
		#partial switch key {
		case .Up, .Down, .Return: return false
		case .Escape: if app.map_view.pressed || alicorn.canvas_area_active(rt) != 0 { return false }
		}
	}
	#partial switch key {
	case .Up, .Down:
		if rt.focused == app.search_node {
			return false
		}
		delta: i32 = -1 if key == .Up else 1
		send(app, Command{op="step", delta=delta, audition=settings_now(app).preview_on_keys})
		app.keyboard_selection = true
		return true
	case .Return:
		// Return presses a focused control. It enters the selection only from
		// the results, or when nothing has the keyboard.
		if focused := alicorn.focused_node(rt); focused != 0 && focused != app.list_node {
			if _, row := row_entry(app, rt, focused); !row { return false }
		}
		if len(app.state.selected.id) > 0 {
			send(
				app,
				Command{
					op="enter",
					id=app.state.selected.id,
					index=app.state.selected.index,
					listing_revision=app.state.listing_revision,
					audition=true,
				},
			)
		}
		return true
	case .Toggle:
		if rt.focused == app.search_node {
			return false
		}
		toggle_playback(app)
		return true
	case .Open_Repository:
		open_folder(app, window)
		return true
	case .Context_Menu:
		focused := alicorn.focused_node(rt)
		info, found := alicorn.node_info(rt, focused)
		return found && open_row_menu(app, window, focused, {info.bounds.x+24, info.bounds.y+info.bounds.h})
	case .Escape:
		if app.settings_open {
			settings_toggle(app, rt)
			ui.invalidate(window, "the settings were closed")
			return true
		}
		if picked(app) && exploring_wanted(app) {
			pick_clear(app)
			return true
		}
		if exploring_wanted(app) {
			close_similar(app)
			return true
		}
		_ = ui.text_buffer_set(&app.search, "")
		send(app, Command{op="search"})
		return true
	case:
		return false
	}
}

describe :: proc(app: ^App, ctx: ^ui.UI) {
	rt := ui.runtime_of(ctx)
	app.builds += 1
	app.rt = rt
	app.viewport_width = int(ui.viewport_bounds(ctx).w)
	punks_styles_ensure(app, rt)

	root := alicorn.container_begin(ctx, .Root, label="punks", style=ui.layout_style(grow=1), color=ui.rgb(BODY))
	if root == 0 { return }
	scope := alicorn.style_environment_push(ctx, alicorn.Style_Environment{theme=app.theme})
	if app.tab_shown != app.state.active_tab { _ = ui.motion_cut(ctx) }
	app.tab_shown = app.state.active_tab
	map_hover_follow(app, rt)
	render_workspace(app, rt, ctx)
	render_settings(app, ctx)
	bindings_update(app, rt)
	alicorn.style_environment_pop(ctx, scope)
	alicorn.container_end(ctx)
}

after_frame :: proc(app: ^App, window: ui.Application_Context) {
	if !app.title_bar_lit { app.title_bar_lit = dark_title_bar() }
	settings_after_frame(app, ui.runtime_of(window))
	pin_after_frame(app, window)
	time_schedule(app, window)
	browse_focus(app, ui.runtime_of(window))
	// The headings are described before the list knows whether it scrolls.
	if results_scrollbar_update(app, ui.runtime_of(window)) {
		ui.invalidate(window, "results scrollbar changed")
	}
}

// browse_focus gives the row that had the keyboard before a search by sound
// the keyboard again, as soon as it is described.
browse_focus :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if !app.browse_return { return }
	if app.window.listing_revision != app.state.listing_revision { return }
	for row in app.window.entries {
		if row.id != app.browse_row { continue }
		node, found := alicorn.node_by_key(rt, alicorn.key_string(row.id), .Button)
		if !found { return }
		if alicorn.focused_node(rt) == app.list_node { _ = alicorn.focus(rt, node) }
		app.browse_return = false
		return
	}
}

// punks_program is everything a host or a test needs to run Punks. It borrows
// app's bindings, so app must already be where it will stay.
punks_program :: proc(app: ^App) -> ui.Program(App) {
	return {
		render=describe,
		render_overlays=render_overlays,
		bindings={bindings=app.bindings[:]},
		on_command=on_command,
		on_start=start,
		on_wake=wake,
		on_stop=stop,
		on_after_frame=after_frame,
		on_dialog=dialog,
		on_file_drop=file_drop,
		on_key=keys,
		on_pointer=punks_pointer,
		on_scroll=punks_scroll,
		on_drag=application_drag,
		on_scheduled_wake=scheduled,
	}
}

// A capture loads real waveforms, so it keeps the audio device but plays at zero
// volume: nothing may be heard while frames are being taken. It also waits for the
// first state, which no capture step could wait for on an empty window.
capture_start :: proc(app: ^App, window: ui.Application_Context) {
	start(app, window)
	send(app, Command{op="volume", value=0})
	for _ in 0..<200 {
		if app.session == nil || (read_state(app) && app.state.ready) { break }
		time.sleep(10 * time.Millisecond)
	}
}

// app_init acquires what must exist before the first description. app_destroy
// releases it after the host has returned.
app_init :: proc(app: ^App) {
	app.requested_offset = -1
	app.map_hover, app.map_hover_row, app.row_hover = -1, -1, -1
	bindings_init(app)
	app.search, _ = ui.text_buffer("", context.allocator)
	for index in 0..<2 {
		_ = arena.arena_init_growing(&app.state_memory[index])
		_ = arena.arena_init_growing(&app.entry_memory[index])
		_ = arena.arena_init_growing(&app.waveform_memory[index])
		_ = arena.arena_init_growing(&app.reference_memory[index])
		_ = arena.arena_init_growing(&app.map_memory[index])
	}
}

app_destroy :: proc(app: ^App) {
	ui.text_buffer_destroy(&app.search)
	delete(app.menu_path)
	delete(app.browse_row)
	fields_destroy(app)
	candidate_destroy(&app.candidate)
	for index in 0..<2 {
		arena.arena_destroy(&app.state_memory[index])
		arena.arena_destroy(&app.entry_memory[index])
		arena.arena_destroy(&app.waveform_memory[index])
		arena.arena_destroy(&app.reference_memory[index])
		arena.arena_destroy(&app.map_memory[index])
	}
}

main :: proc() {
	app := App{dialog_initial_mode="ordinary"}
	sdl_gpu := false
	for arg, index in os.args {
		if arg == "--smoke" {
			app.smoke = true
		}
		if arg == "--smoke-audio" {
			app.smoke = true
			app.smoke_audio = true
		}
		// Plays the first sound of the folder at no volume and reports what
		// showing its playhead cost.
		if arg == "--measure-playback" {
			app.smoke, app.no_settings, app.measure.wanted = true, true, true
		}
		if arg == "--no-audio" {
			app.no_audio = true
		}
		// A capture mutes the volume, which must not become the person's setting.
		if arg == "--no-settings" || arg == "--capture" {
			app.no_settings = true
		}
		if strings.has_prefix(arg, "--search-delay=") {
			ms, _ := strconv.parse_f64(arg[len("--search-delay="):])
			app.search_delay = ms/1000
		}
		if arg == "--trace" {
			app.trace = true
		}
		if arg == "--renderer=sdl-gpu" {
			sdl_gpu = true
		}
		if arg == "--folder" && index+1 < len(os.args) {
			app.initial_path = os.args[index+1]
		}
		initial_prefix := "--dialog-initial="
		if strings.has_prefix(arg, initial_prefix) {
			mode := arg[len(initial_prefix):]
			if mode == "none" || mode == "ordinary" || mode == "extended" {
				app.dialog_initial_mode = mode
			} else {
				fmt.eprintln("Punks: --dialog-initial expects none, ordinary, or extended")
				os.exit(2)
			}
		}
	}

	app_init(&app)
	defer app_destroy(&app)

	program := punks_program(&app)
	// Capture draws with the renderer the window would use.
	if !sdl_gpu { capture_webgpu.use() }
	captured := program
	captured.on_start = capture_start
	if capture.command_line(&app, captured, width=960, height=720) { return }
	if sdl_gpu {
		// The previous renderer, kept for comparison until Alicorn retires it.
		ui.run(&app, program, title="Punks", width=960, height=720)
	} else {
		ui_webgpu.run(&app, program, title="Punks", width=960, height=720)
	}
}
