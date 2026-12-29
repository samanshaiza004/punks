package main

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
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
		if time.tick_since(start) > 30*time.Second {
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
	expect_shown(t, &f, "3 matches in library")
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
	for name in ([]string{"Overall", "Attack", "Back to library"}) {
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
	expect_shown(t, &f, " 5.00 s")
	// Describing again redraws nothing.
	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })
	// Only the row that turned orange draws again, in its new ink.
	redrawn := 0
	for _, revision in thumbnail_revisions(f.h.runtime) { redrawn += int(revision)-1 }
	testing.expect_value(t, redrawn, 1)
}

@(test)
test_program_play_key_answers_the_keyboard_once :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_click(t, &f, "bright.wav")
	if !until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" }) { return }
	for key in ([?]testui.Key{.Return, .Space}) {
		// The key is disabled while the selected sound loads.
		if !until(t, &f, "the sound is loaded", proc(app: ^App) -> bool { return waveform_ready(app) && app.state.playback.status != "loading" }) { return }
		id, found := alicorn.node_by_key(f.h.runtime, alicorn.key_string("audition-start-pause"), .Button)
		testing.expect(t, found && alicorn.focus(f.h.runtime, id), "the play key takes keyboard focus")
		sent := f.app.next_diagnostic_request_id
		testing.expect_value(t, testui.press_key(&f.h, key), testui.Status.Ok)
		testing.expectf(t, f.app.next_diagnostic_request_id == sent+1, "%v sent %d commands", key, f.app.next_diagnostic_request_id-sent)
	}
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

// moving says whether anything on screen still is. Punks itself does not know.
moving :: proc(f: ^Library_Fixture) -> bool { return alicorn.motion_activity(f.h.runtime).active_owners > 0 }

// kept counts the nodes that still hold a place or an entrance to move from.
kept :: proc(f: ^Library_Fixture) -> (count: int) {
	for _, owner in f.h.runtime.motion_owners { if owner.has_translation { count += 1 } }
	return
}

exits :: proc(f: ^Library_Fixture) -> int { return alicorn.motion_exit_stats(f.h.runtime).active }

// settle lets the workspace finish its change.
settle :: proc(t: ^testing.T, f: ^Library_Fixture, loc := #caller_location) {
	for _ in 0..<60 {
		if !moving(f) { return }
		testing.expect_value(t, testui.advance_time(&f.h, 16*time.Millisecond), testui.Status.Ok, loc=loc)
	}
	testing.expect(t, false, "the workspace never settled", loc=loc)
}

// explore lists the sounds like that row's.
explore :: proc(t: ^testing.T, f: ^Library_Fixture, name: string) -> bool {
	select_row_by_name(t, f, name)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, f, "indexing is offered", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" }) { return false }
	expect_click(t, f, "Index sounds")
	return until(t, f, "results", similar_listed)
}

deck_node :: proc(f: ^Library_Fixture) -> alicorn.Node_ID {
	node, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string("audition-deck"), .Container)
	return node
}

deck_bounds :: proc(f: ^Library_Fixture) -> alicorn.Rect {
	node := deck_node(f)
	info, _ := alicorn.node_info(f.h.runtime, node)
	return info.bounds
}

@(test)
test_program_similar_workspace_opens_turns_back_and_restores :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	deck := deck_bounds(&f)
	if !explore(t, &f, "bright.wav") { return }

	// Every frame of the change keeps the deck where it was.
	// The folders are gone from the program at once, and leave the screen after.
	rt := f.h.runtime
	_, sidebar := alicorn.node_by_key(rt, alicorn.key_string("library-sidebar"), .Container)
	testing.expect(t, !sidebar && f.app.folder_node == 0, "the folders take no input")
	testing.expect(t, moving(&f) && exits(&f) > 0, "the change takes time")
	for _ in 0..<5 {
		if !testing.expect_value(t, testui.advance_time(&f.h, 16*time.Millisecond), testui.Status.Ok) { return }
		testing.expect_value(t, f.h.last_turn.descriptions, 0)
		testing.expect_value(t, deck_bounds(&f), deck)
		for command in rt.display {
			if command.owner == deck_node(&f) { testing.expect(t, command.translation == {} && command.opacity == 1, "the deck stays") }
		}
	}
	testing.expect(t, moving(&f), "it is half way")
	// Turned back half way, the folders return from where they are.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "the folder returns", browsing) { return }
	testing.expect(t, exits(&f) > 0, "the map and the comparison leave in turn")
	settle(t, &f)
	testing.expect_value(t, deck_bounds(&f), deck)
	testing.expect_value(t, f.app.state.selected.name, "bright.wav")
	testing.expect(t, map_node(f.h.runtime) == 0, "nothing of the map is left")

	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "results again", similar_listed) { return }
	settle(t, &f)
	testing.expect(t, map_node(f.h.runtime) != 0, "the map is there")
	testing.expect(t, f.app.folder_node == 0, "the folders are folded away")
	testing.expect_value(t, len(f.app.sound_map.points), f.app.state.total)
	testing.expect_value(t, deck_bounds(&f), deck)
	// At rest it asks for no more frames, and holds nothing of what left.
	testing.expect(t, alicorn.motion_exit_stats(rt).resources == 0 && kept(&f) == 0, "no exit or motion is kept")
	builds := f.app.builds
	testing.expect_value(t, testui.advance_time(&f.h, 500*time.Millisecond), testui.Status.Ok)
	testing.expect(t, f.app.builds <= builds+1, "the settled workspace is quiet")
}

// A match can be followed to its new rank, and what the filters leave out goes.
@(test)
test_program_rows_move_to_their_new_place :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	rt := f.h.runtime
	places :: proc(f: ^Library_Fixture) -> map[string]f32 {
		found := make(map[string]f32, allocator=context.temp_allocator)
		for row in f.app.window.entries {
			node, ok := alicorn.node_by_key(f.h.runtime, alicorn.key_string(row.id), .Button)
			if !ok { continue }
			info, _ := alicorn.node_info(f.h.runtime, node)
			y := info.bounds.y
			if owner, moved := f.h.runtime.motion_owners[node]; moved { y += owner.presented_translation[1] }
			found[strings.clone(row.id, context.temp_allocator)] = y
		}
		return found
	}
	for part in ([]string{"Attack", "Tail", "Overall"}) {
		before, order := places(&f), make([dynamic]string, context.temp_allocator)
		for row in f.app.window.entries { append(&order, strings.clone(row.id, context.temp_allocator)) }
		expect_click(t, &f, part)
		if !until(t, &f, "the ranking answers", similar_listed) { return }
		changed := len(order) != len(f.app.window.entries)
		for row, index in f.app.window.entries { changed ||= index < len(order) && order[index] != row.id }
		after := places(&f)
		for id, y in before {
			if now, stays := after[id]; stays { testing.expectf(t, abs(now-y) < ROW_HEIGHT, "%s: %s jumped from %v to %v", part, id, y, now) }
		}
		testing.expect(t, !changed || moving(&f), "a new ranking moves the rows")
		settle(t, &f)
	}
	testing.expect(t, kept(&f) == 0 && !moving(&f), "and leaves nothing running")
}

@(test)
test_program_similar_workspace_snaps_for_reduced_motion :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	_ = alicorn.style_root_accessibility_set(f.h.runtime, alicorn.Accessibility_Appearance_Preferences{reduce_motion=true})
	if !explore(t, &f, "bright.wav") { return }
	testing.expect(t, !moving(&f) && exits(&f) == 0, "no frames in between")
}

@(test)
test_program_explores_from_match_to_match_and_back :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	first := strings.clone(f.app.state.similar.reference, context.temp_allocator)

	// A press on the map chooses the sound drawn there.
	rt := f.h.runtime
	info, _ := alicorn.node_info(rt, map_node(rt))
	size := [2]f32{info.bounds.w, info.bounds.h}
	range, _ := map_range(&f.app)
	chosen := f.app.sound_map.points[1]
	at := map_position(range, chosen.attack_ms, chosen.tail_ms, size)
	expected, near := map_pick(&f.app, at, size)
	testing.expect(t, near, "there is a sound there")
	name := strings.clone(expected.name, context.temp_allocator)
	testing.expect_value(t, pointer(&f, .Move, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	testing.expect_value(t, f.app.map_hover, expected.index)
	testing.expect_value(t, pointer(&f, .Down, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	testing.expect_value(t, pointer(&f, .Up, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	if !until(t, &f, "it is chosen", proc(app: ^App) -> bool { return app.state.selected_index >= 0 }) { return }
	testing.expect_value(t, f.app.state.selected.name, name)

	pane, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string("chart-pane"), .Container)
	select_row_by_name(t, &f, "low one.wav")
	expect_click(t, &f, "Find similar")
	if !until(t, &f, "it is the reference", proc(app: ^App) -> bool {
		return similar_listed(app) && path_basename(app.state.similar.reference) == "low one.wav"
	}) { return }
	// Only rows come and go. The map and the comparison are the same ones.
	still, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string("chart-pane"), .Container)
	testing.expect(t, f.app.state.similar.can_go_back && pane != 0 && still == pane, "the workspace stays open")
	testing.expect_value(t, testui.press_key(&f.h, .Left, alt=true), testui.Status.Ok)
	if !until(t, &f, "the first reference returns", proc(app: ^App) -> bool {
		return similar_listed(app) && path_basename(app.state.similar.reference) == "bright.wav"
	}) { return }
	testing.expect_value(t, f.app.state.similar.reference, first)
	testing.expect_value(t, f.app.state.selected.name, "low one.wav")
	expect_click(t, &f, "Next reference")
	until(t, &f, "and the second again", proc(app: ^App) -> bool {
		return similar_listed(app) && path_basename(app.state.similar.reference) == "low one.wav"
	})
}

@(test)
test_program_stars_a_sound_without_selecting_it :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	row := testui.find(&f.h, {name="bright.wav", match_name=true})
	defer testui.destroy_find_result(&row)
	if !testing.expect_value(t, row.match, testui.Find_Match.Unique) { return }
	b := row.element.bounds
	x := b.x+ROW_PADDING+INDEX_WIDTH+ROW_GAP+STAR_WIDTH/2
	testing.expect_value(t, testui.click_at(&f.h, x, b.y+b.h/2), testui.Status.Ok)
	if !until(t, &f, "it is a favorite", proc(app: ^App) -> bool { return app.state.favorite_count == 1 }) { return }
	testing.expect_value(t, f.app.state.selected_index, -1)
	expect_click(t, &f, "Favorites")
	if !until(t, &f, "favorites list", proc(app: ^App) -> bool { return app.state.favorites_listed && app.state.total == 1 && len(app.window.entries) == 1 }) { return }
	testing.expect_value(t, f.app.window.entries[0].name, "bright.wav")

	select_row_by_name(t, &f, "bright.wav")
	testing.expect_value(t, testui.press_key(&f.h, .F), testui.Status.Ok)
	if !until(t, &f, "it is one no longer", proc(app: ^App) -> bool { return app.state.favorite_count == 0 }) { return }
	expect_click(t, &f, "Favorites")
	until(t, &f, "the folder returns", browsing)
}

// Every size on the way, in both workspaces and between them, keeps the deck
// whole above the status line and reports nothing.
@(test)
test_program_survives_continuous_resizing_and_appearance_changes :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	sweep :: proc(t: ^testing.T, f: ^Library_Fixture, turn_at: int) -> bool {
		for step in 0..<90 {
			width := 360+abs(step*37%1300)
			height := 480+abs(step*23%560)
			if !testing.expect_value(t, testui.resize(&f.h, width, height), testui.Status.Ok) { return false }
			deck := deck_bounds(f)
			testing.expectf(t, deck.w == f32(width) && deck.y > 0 && deck.y+deck.h <= f32(height)-STATUS_HEIGHT,
				"%dx%d puts the deck at %v", width, height, deck)
			if step == turn_at { testing.expect_value(t, testui.advance_time(&f.h, 60*time.Millisecond), testui.Status.Ok) }
		}
		return true
	}
	if !sweep(t, &f, -1) || !explore(t, &f, "bright.wav") { return }
	if !sweep(t, &f, 40) { return }
	settle(t, &f)
	for change in 0..<12 {
		observation := alicorn.Accessibility_Appearance_Observation{
			text_scale=1+f32(change%4)*0.25, text_scale_known=true,
			preferences={increased_contrast=change%2 == 1, reduce_motion=change%3 == 0},
			color_scheme=.Light if change%2 == 0 else .Dark,
		}
		testing.expect_value(t, testui.set_appearance(&f.h, observation), testui.Status.Ok)
	}
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	until(t, &f, "the folder returns", browsing)
}

// Set PUNKS_SOAK to a number of selections for a long session; it then prints
// the memory in use on the way.
@(test)
test_program_long_auditioning_keeps_its_size :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	rounds := 120
	soak := os.get_env("PUNKS_SOAK", context.temp_allocator)
	if wanted, ok := strconv.parse_int(soak); ok { rounds = wanted }
	nodes := 0
	for round in 0..<rounds {
		row := f.app.window.entries[round%len(f.app.window.entries)]
		send(&f.app, Command{op="select", id=row.id, index=row.index, listing_revision=f.app.state.listing_revision, audition=true})
		sent := f.app.next_diagnostic_request_id
		start := time.tick_now()
		for f.app.state.last_request_id < sent && time.tick_since(start) < 8*time.Second {
			if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(200*time.Microsecond) }
		}
		if round%100 == 60 {
			if nodes == 0 { nodes = len(f.h.runtime.nodes) }
			testing.expectf(t, len(f.h.runtime.nodes) <= nodes+40, "%d nodes after %d rounds, from %d", len(f.h.runtime.nodes), round, nodes)
		}
		if len(soak) > 0 && round%(max(1, rounds/8)) == 0 { fmt.eprintfln("soak %d: %d MB, %d nodes", round, private_megabytes(), len(f.h.runtime.nodes)) }
		free_all(context.temp_allocator)
	}
}

@(test)
test_program_filters_by_length_and_kind :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_gone(t, &f, "Any length")
	expect_click(t, &f, "Filters")
	expect_click(t, &f, "Over 5 s")
	// The file is exactly 5 s long, and its folder stays for browsing.
	if !until(t, &f, "the long one is left", proc(app: ^App) -> bool {
		return filtering(app) && app.state.filter.total == 0 && app.state.total == 2 && len(app.window.entries) == 2
	}) { return }
	testing.expect_value(t, f.app.window.entries[1].name, "long.wav")
	testing.expect_value(t, node_text(&f, "result-count"), "2 results")

	// It goes along into the folder, which has nothing that long.
	click_folder(t, &f, "Kicks")
	if !until(t, &f, "nothing matches", proc(app: ^App) -> bool {
		return len(app.state.breadcrumbs) == 2 && app.state.total == 0 && app.state.filter.total == 0
	}) { return }
	expect_shown(t, &f, "No sounds match the filters")
	expect_click(t, &f, "Under 1 s")
	if !until(t, &f, "both kicks", proc(app: ^App) -> bool { return app.state.total == 2 }) { return }
	expect_click(t, &f, "wav")
	if !until(t, &f, "the kind is kept", proc(app: ^App) -> bool { return len(app.state.filter.kinds) == 1 && app.state.total == 2 }) { return }
	testing.expect_value(t, f.app.state.filter.max_seconds, 1)

	// Closing the bar keeps the filter; only Clear drops it.
	expect_click(t, &f, "Filters")
	expect_gone(t, &f, "Any length")
	testing.expect(t, filtering(&f.app), "the filter outlives its bar")
	expect_click(t, &f, "Filters")
	expect_click(t, &f, "Clear")
	until(t, &f, "it is cleared", proc(app: ^App) -> bool { return !filtering(app) && app.state.total == 2 })
	expect_gone(t, &f, "Clear")
}
