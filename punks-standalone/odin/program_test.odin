package main

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import alicorn "alicorn:runtime"
import "alicorn:testui"

// These run the whole program against the real backend, on files they create.

Handle :: testui.Test_Handle(App)

Library_Fixture :: struct {
	root, outside: string,
	app: App,
	h: Handle,
}

write_tone :: proc(t: ^testing.T, path: string, hz, seconds: f64, decay := 9.0) {
	rate :: 22_050
	count := int(seconds*rate)
	bytes := make([]u8, 44+count*2, context.temp_allocator)
	copy(bytes[0:], "RIFF")
	_ = endian.put_u32(bytes[4:], .Little, u32(36+count*2))
	copy(bytes[8:], "WAVEfmt ")
	_ = endian.put_u32(bytes[16:], .Little, 16)
	_ = endian.put_u16(bytes[20:], .Little, 1)
	_ = endian.put_u16(bytes[22:], .Little, 1)
	_ = endian.put_u32(bytes[24:], .Little, rate)
	_ = endian.put_u32(bytes[28:], .Little, rate*2)
	_ = endian.put_u16(bytes[32:], .Little, 2)
	_ = endian.put_u16(bytes[34:], .Little, 16)
	copy(bytes[36:], "data")
	_ = endian.put_u32(bytes[40:], .Little, u32(count*2))
	for i in 0..<count {
		at := f64(i)/rate
		value := math.sin(2*math.PI*hz*at)*math.exp(-at*decay)*26_000
		_ = endian.put_i16(bytes[44+i*2:], .Little, i16(value))
	}
	testing.expect(t, os.write_entire_file(path, bytes) == nil, path)
}

fixture_open :: proc(t: ^testing.T, f: ^Library_Fixture) -> bool {
	base, err := os.make_directory_temp("", "punks-ui-*", context.allocator)
	if !testing.expect(t, err == nil, "a temporary folder") { return false }
	defer delete(base)
	f.root, _ = filepath.join({base, "library"}, context.allocator)
	f.outside, _ = filepath.join({base, "mine.wav"}, context.allocator)
	kicks, _ := filepath.join({f.root, "Kicks"}, context.temp_allocator)
	_ = os.make_directory(f.root)
	_ = os.make_directory(kicks)
	join :: proc(a, b: string) -> string {
		path, _ := filepath.join({a, b}, context.temp_allocator)
		return path
	}
	write_tone(t, f.outside, 61, 0.3)
	write_tone(t, join(kicks, "low one.wav"), 60, 0.3)
	write_tone(t, join(kicks, "low two.wav"), 64, 0.3)
	write_tone(t, join(f.root, "bright.wav"), 2400, 0.3)
	write_tone(t, join(f.root, "long.wav"), 60, 5, decay=0)

	app_init(&f.app)
	f.app.no_audio, f.app.no_settings = true, true
	f.app.initial_path = f.root
	status: testui.Status
	f.h, status = testui.open(&f.app, punks_program(&f.app), width=1100, height=760)
	return testing.expect_value(t, status, testui.Status.Ok)
}

fixture_close :: proc(f: ^Library_Fixture) {
	testui.close(&f.h)
	app_destroy(&f.app)
	_ = os.remove_all(filepath.dir(f.root))
	delete(f.root)
	delete(f.outside)
}

// until delivers backend wakes, as a host does, until the state is as wanted.
until :: proc(t: ^testing.T, f: ^Library_Fixture, what: string, done: proc(app: ^App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for !done(&f.app) {
		if time.tick_since(start) > 8*time.Second {
			return testing.expectf(t, false, "never happened: %s (error %q)", what, f.app.state.error, loc=loc)
		}
		if testui.wake_pending(&f.h) {
			testing.expect_value(t, testui.wake(&f.h), testui.Status.Ok, loc=loc)
		} else {
			time.sleep(2*time.Millisecond)
		}
	}
	return true
}

browsing :: proc(app: ^App) -> bool {
	return app.state.ready && app.state.total == 3 && len(app.window.entries) == 3 && !similar_open(app)
}
similar_listed :: proc(app: ^App) -> bool {
	return app.state.similar.status == "ready" && app.state.similar.listed
}

expect_click :: proc(t: ^testing.T, f: ^Library_Fixture, name: string, loc := #caller_location) {
	testing.expect_value(t, testui.click(&f.h, name), testui.Status.Ok, loc=loc)
}

expect_shown :: proc(t: ^testing.T, f: ^Library_Fixture, text: string, loc := #caller_location) {
	report := testui.expect_text(&f.h, text)
	testing.expect(t, report.ok, testui.text_diagnostic(&f.h, text, report), loc=loc)
}

@(test)
test_program_browses_and_searches_by_name :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })

	testing.expect_value(t, testui.click(&f.h, "Search"), testui.Status.Ok)
	testing.expect_value(t, testui.type_text(&f.h, "low"), testui.Status.Ok)
	testing.expect_value(t, testui.advance_time(&f.h, 160*time.Millisecond), testui.Status.Ok)
	until(t, &f, "names match", proc(app: ^App) -> bool { return app.state.query == "low" && app.state.total == 2 })

	// A letter belongs to the text field, not to the shortcut.
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	testing.expect_value(t, testui.last_turn(&f.h).binding_command, alicorn.Action_ID(0))
	// It is a shortcut again as soon as the keyboard leaves the field.
	testing.expect_value(t, testui.press_key(&f.h, .Tab), testui.Status.Ok)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	testing.expect_value(t, testui.last_turn(&f.h).binding_command, COMMAND_FIND_SIMILAR)
	testing.expect_value(t, testui.press_key(&f.h, .Tab, shift=true), testui.Status.Ok)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	testing.expect_value(t, testui.last_turn(&f.h).binding_command, alicorn.Action_ID(0))
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	until(t, &f, "the folder returns", browsing)
}

@(test)
test_program_finds_similar_sounds_to_a_dropped_file :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	testing.expect_value(t, testui.drop_file(&f.h, f.outside), testui.Status.Ok)
	if !until(t, &f, "indexing is offered", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" }) { return }
	expect_shown(t, &f, "Sounds like mine.wav")
	expect_shown(t, &f, "Not indexed yet. Covers sounds up to 4 seconds.")
	testing.expect_value(t, f.app.state.total, 3)

	expect_click(t, &f, "Index sounds")
	if !until(t, &f, "results", similar_listed) { return }
	testing.expect_value(t, f.app.state.total, 3)
	testing.expect_value(t, f.app.window.entries[2].name, "bright.wav")
	testing.expect_value(t, f.app.window.entries[0].folder, "Kicks")
	testing.expect(t, len(f.app.reference.peaks) > 0, "the reference has a waveform")
	expect_shown(t, &f, "Closest first, from library")
	testing.expect_value(t, alicorn.focused_node(f.h.runtime), f.app.list_node)
	// The status line itself is showing that this session has no audio.
	testing.expect_value(t, index_summary(&f.app), "3 sounds indexed, 1 longer than 4 seconds left out")

	expect_click(t, &f, "Attack")
	until(t, &f, "another part", proc(app: ^App) -> bool { return similar_listed(app) && app.state.similar.part == "attack" })

	// The arrows audition results.
	testing.expect_value(t, testui.press_key(&f.h, .Down), testui.Status.Ok)
	until(t, &f, "a result selects", proc(app: ^App) -> bool { return app.state.selected_index == 0 })

	result := strings.clone(f.app.state.selected.name, context.temp_allocator)
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	until(t, &f, "the folder returns", browsing)
	// The first result is the closest kick, which the folder does not list.
	testing.expect(t, result != "bright.wav", result)
	expect_gone(t, &f, result)
	for name in ([]string{"Overall", "Attack", "Close similar sounds"}) {
		gone := testui.find(&f.h, {name=name, match_name=true})
		testing.expect_value(t, gone.match, testui.Find_Match.None)
		testui.destroy_find_result(&gone)
	}
}

@(test)
test_program_finds_similar_from_a_row_and_by_key :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	row := testui.find(&f.h, {name="bright.wav", match_name=true})
	defer testui.destroy_find_result(&row)
	if !testing.expect_value(t, row.match, testui.Find_Match.Unique) { return }
	testing.expect_value(t, testui.click_at(&f.h, row.element.bounds.x+40, row.element.bounds.y+10,
		alicorn.POINTER_BUTTON_SECONDARY), testui.Status.Ok)
	menu := testui.find(&f.h, {role=.Menu_Item, name="Find similar", match_role=true, match_name=true})
	defer testui.destroy_find_result(&menu)
	if !testing.expect_value(t, menu.match, testui.Find_Match.Unique) { return }
	testing.expect_value(t, testui.click(&f.h, &menu.element), testui.Status.Ok)
	if !until(t, &f, "indexing is offered", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" }) { return }
	expect_shown(t, &f, "Sounds like bright.wav")
	expect_click(t, &f, "Close similar sounds")
	until(t, &f, "the search closes", browsing)

	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	until(t, &f, "the key searches", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" })

	// A sound over the limit is refused with the reason, and stays playable.
	expect_click(t, &f, "long.wav")
	until(t, &f, "the long file selects", proc(app: ^App) -> bool { return app.state.selected.name == "long.wav" })
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	until(t, &f, "it is refused", proc(app: ^App) -> bool { return app.state.similar.status == "failed" })
	expect_shown(t, &f, "Longer than 4 seconds. Punks can play this sound but not search by it yet.")
	testing.expect_value(t, f.app.state.total, 3)
}

// expect_gone asserts that nothing of that name is left in the semantic tree.
expect_gone :: proc(t: ^testing.T, f: ^Library_Fixture, name: string, loc := #caller_location) {
	found := testui.find(&f.h, {name=name, match_name=true})
	defer testui.destroy_find_result(&found)
	testing.expectf(t, found.match == .None, "%q is still in the semantic tree: %v", name, found.match, loc=loc)
}

// The folder tree and the results both show a folder's name.
click_folder :: proc(t: ^testing.T, f: ^Library_Fixture, name: string) {
	found := testui.find(&f.h, {role=.Tree_Item, name=name, match_role=true, match_name=true})
	defer testui.destroy_find_result(&found)
	if testing.expect_value(t, found.match, testui.Find_Match.Unique) {
		testing.expect_value(t, testui.click(&f.h, &found.element), testui.Status.Ok)
	}
}

// node_text is what the text node of that key says, or "" when there is none.
node_text :: proc(f: ^Library_Fixture, key: string) -> string {
	id, found := alicorn.node_by_key(f.h.runtime, alicorn.key_string(key), .Text)
	if !found { return "" }
	return f.h.runtime.nodes[id].text
}

@(test)
test_program_says_one_thing_about_each_state :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	testing.expect_value(t, node_text(&f, "audition-track-name"), "Select an audio file")
	testing.expect_value(t, node_text(&f, "waveform-status"), "")
	testing.expect_value(t, node_text(&f, "audio-notice"), "Audio output unavailable")
	testing.expect_value(t, node_text(&f, "application-status"), "3 items")

	// The backend refuses to play; that is the same fact, not another error.
	// The sound can still be seen.
	select_row_by_name(t, &f, "bright.wav")
	if !until(t, &f, "the waveform arrives", proc(app: ^App) -> bool { return waveform_ready(app) && app.state.playback.status == "idle" }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	testing.expect_value(t, f.app.waveform.file, f.app.state.selected.path)
	testing.expect_value(t, node_text(&f, "No waveform available"), "")
	testing.expect_value(t, node_text(&f, "waveform-status"), "")
	testing.expect_value(t, node_text(&f, "application-status"), "3 items")

	// A command error reaches the status line and goes with the next success.
	send(&f.app, Command{op="nonsense"})
	if !until(t, &f, "the command fails", proc(app: ^App) -> bool { return len(app.state.error) > 0 && app.state.error != app.state.audio_error }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	testing.expect_value(t, node_text(&f, "application-status"), f.app.state.error)
	f.app.error = "Folder dialog failed"
	select_row_by_name(t, &f, "long.wav")
	testing.expect_value(t, node_text(&f, "application-status"), "3 items")

	// A file that cannot be loaded says so in the deck, and only there.
	broken, _ := filepath.join({f.root, "bright.wav"}, context.temp_allocator)
	_ = os.write_entire_file(broken, "not audio")
	select_row_by_name(t, &f, "bright.wav")
	if !until(t, &f, "it fails", proc(app: ^App) -> bool { return app.state.error_file == app.state.selected.path }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	failure := fmt.tprintf("Could not load this file: %s", f.app.state.error)
	// Drawn, not merely described: it was once laid out with no width.
	testing.expect_value(t, node_text(&f, failure), failure)
	placeholder, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string(failure), .Text)
	info, _ := alicorn.node_info(f.h.runtime, placeholder)
	testing.expectf(t, info.bounds.w > 100, "placeholder width %v", info.bounds.w)
	testing.expect_value(t, node_text(&f, "application-status"), "3 items")
	select_row_by_name(t, &f, "long.wav")
	testing.expect_value(t, f.app.state.error_file, "")
}

@(test)
test_program_return_presses_the_focused_control :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	// Next keeps the keyboard after a click, and Return presses it again.
	expect_click(t, &f, "Next")
	if !until(t, &f, "the first row selects", proc(app: ^App) -> bool { return app.state.selected_index == 0 }) { return }
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	if !until(t, &f, "Next is pressed", proc(app: ^App) -> bool { return app.state.selected_index == 1 }) { return }
	testing.expect_value(t, f.app.state.total, 3)

	// From a row, Return still enters the folder, here one stepped to by arrow.
	select_row_by_name(t, &f, "bright.wav")
	testing.expect_value(t, testui.press_key(&f.h, .Up), testui.Status.Ok)
	if !until(t, &f, "the folder selects", proc(app: ^App) -> bool { return app.state.selected.name == "Kicks" }) { return }
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	until(t, &f, "the folder opens", proc(app: ^App) -> bool { return app.state.total == 2 })
}

@(test)
test_program_offers_to_update_a_stale_index :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	send(&f.app, Command{op="index_sounds"})
	if !until(t, &f, "indexed", proc(app: ^App) -> bool { return len(app.state.indexing.report.library) > 0 }) { return }
	expect_gone(t, &f, "Update index (1)")

	added, _ := filepath.join({f.root, "added.wav"}, context.temp_allocator)
	write_tone(t, added, 70, 0.3)
	send(&f.app, Command{op="open", path=f.root})
	if !until(t, &f, "it is noticed", proc(app: ^App) -> bool { return app.state.indexing.stale_files == 1 }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	expect_click(t, &f, "Update index (1)")
	if !until(t, &f, "it catches up", proc(app: ^App) -> bool { return !app.state.indexing.active && app.state.indexing.stale_files == 0 && app.state.indexing.report.sounds == 4 }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	expect_gone(t, &f, "Update index (1)")
}

select_row_by_name :: proc(t: ^testing.T, f: ^Library_Fixture, name: string) {
	expect_click(t, f, name)
	start := time.tick_now()
	for f.app.state.selected.name != name && time.tick_since(start) < 8*time.Second {
		if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(2*time.Millisecond) }
	}
	testing.expect_value(t, f.app.state.selected.name, name)
}

@(test)
test_program_rows_leave_the_semantic_tree_with_their_listing :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	// A search that finds nothing removes the list altogether.
	select_row_by_name(t, &f, "bright.wav")
	testing.expect_value(t, testui.click(&f.h, "Search"), testui.Status.Ok)
	testing.expect_value(t, testui.type_text(&f.h, "nothing like it"), testui.Status.Ok)
	testing.expect_value(t, testui.advance_time(&f.h, 160*time.Millisecond), testui.Status.Ok)
	if !until(t, &f, "no matches", proc(app: ^App) -> bool { return app.state.query != "" && app.state.total == 0 }) { return }
	expect_gone(t, &f, "bright.wav")
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "the folder returns", browsing) { return }

	// Closing a search leaves none of its results behind.
	testing.expect_value(t, testui.click(&f.h, "Search"), testui.Status.Ok)
	testing.expect_value(t, testui.type_text(&f.h, "low"), testui.Status.Ok)
	testing.expect_value(t, testui.advance_time(&f.h, 160*time.Millisecond), testui.Status.Ok)
	if !until(t, &f, "names match", proc(app: ^App) -> bool { return app.state.query == "low" && app.state.total == 2 && len(app.window.entries) == 2 }) { return }
	select_row_by_name(t, &f, "low two.wav")
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "the folder returns", browsing) { return }
	expect_gone(t, &f, "low two.wav")

	// Entering a folder replaces the rows.
	select_row_by_name(t, &f, "long.wav")
	click_folder(t, &f, "Kicks")
	if !until(t, &f, "the folder opens", proc(app: ^App) -> bool { return app.state.total == 2 && len(app.window.entries) == 2 }) { return }
	expect_gone(t, &f, "long.wav")
}

@(test)
test_program_selected_row_keeps_its_place_when_scrolled_away :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	for i in 0..<40 {
		path, _ := filepath.join({f.root, "Kicks", fmt.tprintf("zz %02d.wav", i)}, context.temp_allocator)
		write_tone(t, path, 100, 0.05)
	}
	click_folder(t, &f, "Kicks")
	if !until(t, &f, "the folder opens", proc(app: ^App) -> bool { return app.state.total == 42 }) { return }
	select_row_by_name(t, &f, "low one.wav")

	_ = alicorn.scroll_region_set_offset(f.h.runtime, f.app.list_node, 30*ROW_HEIGHT)
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	row := testui.find(&f.h, {name="low one.wav", match_name=true})
	defer testui.destroy_find_result(&row)
	if testing.expect_value(t, row.match, testui.Find_Match.Unique) {
		testing.expect_value(t, row.element.role, alicorn.Semantic_Role.List_Box_Option)
		testing.expect(t, alicorn.semantic_states_has(row.element.states, .Selected), "still selected")
		testing.expect(t, row.element.visual_node == 0, "it has no node while scrolled away")
		node, found := alicorn.semantic_node_lookup(f.h.runtime, row.element.semantic_id)
		testing.expect(t, found && node.position_in_set == 0 && node.size_of_set == 42,
			fmt.tprintf("position in the list: %d of %d", node.position_in_set, node.size_of_set))
	}

	expect_click(t, &f, "Up")
	if !until(t, &f, "the parent lists", browsing) { return }
	expect_gone(t, &f, "low one.wav")
}

@(test)
test_program_next_starts_the_list_and_space_is_playback :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }

	testing.expect_value(t, f.app.state.selected_index, -1)
	expect_click(t, &f, "Next")
	if !until(t, &f, "the first row selects", proc(app: ^App) -> bool { return app.state.selected_index == 0 }) { return }

	// Next still has the keyboard after that click. Space plays; it must not
	// press Next again.
	sent := f.app.next_diagnostic_request_id
	testing.expect_value(t, testui.press_key(&f.h, .Space), testui.Status.Ok)
	if !until(t, &f, "one command", proc(app: ^App) -> bool { return app.state.last_request_id == app.next_diagnostic_request_id }) { return }
	testing.expect_value(t, f.app.next_diagnostic_request_id, sent+1)
	testing.expect_value(t, f.app.state.selected_index, 0)
}

thumbnailed :: proc(app: ^App) -> bool {
	for entry in app.window.entries {
		if !entry.directory && len(entry.thumbnail) != 2*THUMBNAIL_BUCKETS { return false }
	}
	return browsing(app)
}

thumbnail_revisions :: proc(rt: ^alicorn.Runtime) -> map[alicorn.Node_ID]u64 {
	found := make(map[alicorn.Node_ID]u64, allocator=context.temp_allocator)
	for id, node in rt.nodes {
		if node.kind == .Custom_Surface && node.label == "thumbnail" { found[id] = u64(node.surface_payload_revision) }
	}
	return found
}

@(test)
test_program_rows_gain_thumbnails_and_go_quiet :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	listing := f.app.state.listing_revision
	if !until(t, &f, "every sound has a thumbnail", thumbnailed) { return }
	testing.expect_value(t, f.app.state.listing_revision, listing)
	// Kicks is a folder, then bright.wav and long.wav.
	drawn := thumbnail_revisions(f.h.runtime)
	testing.expect_value(t, len(drawn), 2)
	for _, revision in drawn { testing.expect(t, revision == 1, "the row drew its thumbnail once") }
	expect_shown(t, &f, "5.00 s")
	// Describing again redraws nothing.
	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })
	for _, revision in thumbnail_revisions(f.h.runtime) { testing.expect_value(t, revision, 1) }
}

pointer :: proc(f: ^Library_Fixture, kind: alicorn.Pointer_Kind, x, y: f32) -> testui.Status {
	return testui.step(&f.h, testui.Input{kind=.Pointer, pointer=alicorn.Pointer_Event{
		kind=kind, x=x, y=y, button=0 if kind == .Move else alicorn.POINTER_BUTTON_PRIMARY, click_count=1}})
}

// The playhead is drawn from the description, so a drag moves it, and only it,
// without the backend answering.
@(test)
test_program_drag_moves_the_playhead_and_not_the_peaks :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_click(t, &f, "bright.wav")
	if !until(t, &f, "the waveform loads", waveform_ready) { return }

	rt := f.h.runtime
	revision :: proc(rt: ^alicorn.Runtime, key: string) -> u64 { return u64(rt.nodes[canvas_node(rt, key)].surface_payload_revision) }
	info, _ := alicorn.node_info(rt, waveform_seek_node(rt))
	y := info.bounds.y+info.bounds.h/2
	testing.expect_value(t, pointer(&f, .Down, info.bounds.x+0.2*info.bounds.w, y), testui.Status.Ok)
	peaks := revision(rt, "waveform-peaks")
	for step in 3..<8 {
		head := revision(rt, "waveform-playhead")
		testing.expect_value(t, pointer(&f, .Move, info.bounds.x+f32(step)/10*info.bounds.w, y), testui.Status.Ok)
		testing.expect(t, revision(rt, "waveform-playhead") > head, "each move draws the playhead in the same turn")
	}
	testing.expect_value(t, revision(rt, "waveform-peaks"), peaks)
	testing.expect_value(t, pointer(&f, .Up, info.bounds.x+0.7*info.bounds.w, y), testui.Status.Ok)
}
