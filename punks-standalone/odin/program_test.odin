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
import ui "alicorn:ui"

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
	// Escape leaves the sounds like this one, then the search by name.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	testing.expect(t, !exploring_wanted(&f.app), "the first Escape is for the search by sound")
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
	testing.expect(t, map_node(f.h.runtime) != 0 && path_basename(f.app.state.similar.reference) == "mine.wav", "the map is there, with A")
	expect_shown(t, &f, "Not indexed yet. Covers sounds up to 4 seconds.")
	testing.expect_value(t, f.app.state.total, 0)

	expect_click(t, &f, "Index sounds")
	if !until(t, &f, "results", similar_listed) { return }
	testing.expect_value(t, f.app.state.total, 3)
	testing.expect_value(t, f.app.window.entries[2].name, "bright.wav")
	testing.expect_value(t, f.app.window.entries[0].folder, "Kicks")
	testing.expect(t, len(f.app.reference.peaks) > 0, "the reference has a waveform")
	expect_shown(t, &f, "3 matches")
	focused_key, _ := alicorn.node_identity_key(f.h.runtime, alicorn.focused_node(f.h.runtime))
	testing.expectf(t, alicorn.focused_node(f.h.runtime) == f.app.list_node, "focused: %v", focused_key)
	// The status line itself is showing that this session has no audio.
	report := f.app.state.indexing.report
	testing.expect(t, library_reported(&f.app) && report.sounds == 3 && report.too_long == 1 && report.failed == 0, "the report says what was left out")

	expect_click(t, &f, "Attack")
	until(t, &f, "another part", proc(app: ^App) -> bool { return similar_listed(app) && app.state.similar.part == "attack" })

	// The closest match is chosen and not played; the arrows go on from it.
	testing.expect_value(t, f.app.state.selected_index, 0)
	testing.expect_value(t, f.app.state.playback.status, "idle")
	testing.expect_value(t, testui.press_key(&f.h, .Down), testui.Status.Ok)
	until(t, &f, "the next selects", proc(app: ^App) -> bool { return app.state.selected_index == 1 })
	testing.expect_value(t, testui.press_key(&f.h, .Up), testui.Status.Ok)
	until(t, &f, "the closest selects", proc(app: ^App) -> bool { return app.state.selected_index == 0 })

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
	testing.expect(t, map_node(f.h.runtime) != 0, "the map is there")
	expect_click(t, &f, "Back to library")
	until(t, &f, "the search closes", browsing)

	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	until(t, &f, "the key searches", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" })

	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	until(t, &f, "Escape goes back", browsing)
	// A sound over the limit is refused with the reason, and stays playable.
	expect_click(t, &f, "long.wav")
	until(t, &f, "the long file selects", proc(app: ^App) -> bool { return app.state.selected.name == "long.wav" })
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	until(t, &f, "it is refused", proc(app: ^App) -> bool { return app.state.similar.status == "failed" })
	expect_shown(t, &f, "Longer than 4 seconds, so Punks can't search by it yet.")
	testing.expect_value(t, f.app.state.total, 0)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	until(t, &f, "S goes back too", browsing)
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
	testing.expect_value(t, node_text(&f, "application-status"), "")

	// The backend refuses to play; that is the same fact, not another error.
	// The sound can still be seen.
	select_row_by_name(t, &f, "bright.wav")
	if !until(t, &f, "the waveform arrives", proc(app: ^App) -> bool { return waveform_ready(app) && app.state.playback.status == "idle" }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	testing.expect_value(t, f.app.waveform.file, f.app.state.selected.path)
	testing.expect_value(t, node_text(&f, "No waveform available"), "")
	testing.expect_value(t, node_text(&f, "waveform-status"), "")
	testing.expect_value(t, node_text(&f, "application-status"), "")

	// A command error reaches the status line and goes with the next success.
	send(&f.app, Command{op="nonsense"})
	if !until(t, &f, "the command fails", proc(app: ^App) -> bool { return len(app.state.error) > 0 && app.state.error != app.state.audio_error }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	testing.expect_value(t, node_text(&f, "application-status"), f.app.state.error)
	f.app.error = "Folder dialog failed"
	select_row_by_name(t, &f, "long.wav")
	testing.expect_value(t, node_text(&f, "application-status"), "")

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
	testing.expect_value(t, node_text(&f, "application-status"), "")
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
	expect_gone(t, &f, "Update index")

	added, _ := filepath.join({f.root, "added.wav"}, context.temp_allocator)
	write_tone(t, added, 70, 0.3)
	send(&f.app, Command{op="open", path=f.root})
	if !until(t, &f, "it is noticed", proc(app: ^App) -> bool { 
		// While the folder is read the status line says that, not what to do next.
		return app.state.indexing.stale_files == 1 && !app.state.scanning && !app.state.searching
	}) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	expect_click(t, &f, "Update index")
	if !until(t, &f, "it catches up", proc(app: ^App) -> bool { return !app.state.indexing.active && app.state.indexing.stale_files == 0 && app.state.indexing.report.sounds == 4 }) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	expect_gone(t, &f, "Update index")
}

select_row_by_name :: proc(t: ^testing.T, f: ^Library_Fixture, name: string) {
	// The map has the same sounds as the list, so the name alone is not enough.
	for entry in f.app.window.entries {
		if entry.name != name { continue }
		row := testui.find(&f.h, {key=alicorn.key_string(entry.id), match_key=true})
		defer testui.destroy_find_result(&row)
		if testing.expect_value(t, row.match, testui.Find_Match.Unique) {
			testing.expect_value(t, testui.click(&f.h, &row.element), testui.Status.Ok)
		}
		wait_selected(t, f, name)
		return
	}
	testing.expectf(t, false, "%q is not in the list", name)
}

wait_selected :: proc(t: ^testing.T, f: ^Library_Fixture, name: string) {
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
	// A chosen row keeps the color of its waveform.
	redrawn := 0
	for _, revision in thumbnail_revisions(f.h.runtime) { redrawn += int(revision)-1 }
	testing.expect_value(t, redrawn, 0)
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

// The playhead follows the pointer in the same turn, without the backend
// answering, and moves without being drawn again.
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
		_, before, _, _ := alicorn.motion_follow_state(rt, canvas_node(rt, "waveform-playhead"))
		testing.expect_value(t, pointer(&f, .Move, info.bounds.x+f32(step)/10*info.bounds.w, y), testui.Status.Ok)
		_, after, active, _ := alicorn.motion_follow_state(rt, canvas_node(rt, "waveform-playhead"))
		testing.expectf(t, after > before && !active, "each move shows in the same turn: %v to %v", before, after)
		testing.expect_value(t, revision(rt, "waveform-playhead"), head)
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
	testui.expect_settled(t, &f.h, within=960*time.Millisecond, loc=loc)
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
	select_row_by_name(t, &f, "bright.wav")
	before := testui.moment(&f.h)
	defer testui.moment_destroy(&before)
	if !explore(t, &f, "bright.wav") { return }

	// Every frame of the change keeps the deck where it was.
	// The folders are gone from the program at once, and leave the screen after.
	rt := f.h.runtime
	_, sidebar := alicorn.node_by_key(rt, alicorn.key_string("library-sidebar"), .Container)
	testing.expect(t, !sidebar && f.app.folder_node == 0, "the folders take no input")
	testing.expect(t, moving(&f) && exits(&f) > 0, "the change takes time")
	described := f.h.description_epoch
	if !testui.expect_still(t, &f.h, "audition-deck", during=80*time.Millisecond, since=&before) { return }
	midway := testui.moment(&f.h)
	defer testui.moment_destroy(&midway)
	testing.expect(t, len(midway.moving) > 0, "it is half way")
	testing.expect_value(t, midway.description, described)
	testing.expect_value(t, len(testui.moment_ghosts(midway)), 0)
	// Turned back half way, the folders return from where they are.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "the folder returns", browsing) { return }
	testing.expect(t, exits(&f) > 0, "the map and the comparison leave in turn")
	settle(t, &f)
	testui.expect_still(t, &f.h, "audition-deck", since=&before)
	testing.expect_value(t, f.app.state.selected.name, "bright.wav")
	testing.expect(t, map_node(f.h.runtime) == 0, "nothing of the map is left")

	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "results again", similar_listed) { return }
	settle(t, &f)
	testing.expect(t, map_node(f.h.runtime) != 0, "the map is there")
	testing.expect(t, f.app.folder_node == 0, "the folders are folded away")
	testing.expect_value(t, len(f.app.sound_map.points), f.app.state.total)
	testui.expect_still(t, &f.h, "audition-deck", since=&before)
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
	at := map_place(f.app.map_view, range, map_shape_of(chosen), size).at
	expected, near := map_target_point(&f.app, alicorn.canvas_target_at(rt, map_node(rt), at))
	testing.expect(t, near, "there is a sound there")
	name := strings.clone(expected.name, context.temp_allocator)
	testing.expect_value(t, pointer(&f, .Move, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	testing.expect_value(t, f.app.map_hover_row, expected.index)
	testing.expect_value(t, pointer(&f, .Down, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	testing.expect_value(t, pointer(&f, .Up, info.bounds.x+at.x, info.bounds.y+at.y), testui.Status.Ok)
	wait_selected(t, &f, name)

	pane, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string("chart-pane"), .Container)
	select_row_by_name(t, &f, "low one.wav")
	testing.expect_value(t, testui.press_key(&f.h, .R), testui.Status.Ok)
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
	expect_click(t, &f, "Forward")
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
	x := b.x+ROW_PADDING+LAMP_WIDTH+ROW_GAP+STAR_WIDTH/2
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

bounds_of :: proc(t: ^testing.T, f: ^Library_Fixture, key: string, kind: alicorn.Node_Kind, loc := #caller_location) -> alicorn.Rect {
	node, found := alicorn.node_by_key(f.h.runtime, alicorn.key_string(key), kind)
	testing.expect(t, found, key, loc=loc)
	info, _ := alicorn.node_info(f.h.runtime, node)
	return info.bounds
}

// One key goes both ways from one place, and a second press while the first is
// still being answered turns it back.
@(test)
test_program_find_similar_is_one_key_both_ways :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	keys := [?]string{"audition-find-similar", "navigate-back", "navigate-forward", "navigate-up"}
	open: [len(keys)]alicorn.Rect
	for key, i in keys { open[i] = bounds_of(t, &f, key, .Button) }
	expect_gone(t, &f, "Find similar")
	expect_click(t, &f, "Back to library")
	if !until(t, &f, "the folder returns", browsing) { return }
	settle(t, &f)
	for key, i in keys { testing.expectf(t, bounds_of(t, &f, key, .Button) == open[i], "%s moved", key) }
	testing.expect_value(t, f.app.state.selected.name, "bright.wav")

	// No backend answer is let in between these two.
	expect_click(t, &f, "Find similar")
	testing.expect(t, exploring_wanted(&f.app), "asked for")
	expect_click(t, &f, "Back to library")
	testing.expect(t, !exploring_wanted(&f.app), "and turned back")
	until(t, &f, "both are answered", proc(app: ^App) -> bool { return app.state.last_request_id >= app.explore_request })
	testing.expect(t, browsing(&f.app), "the library is there")

	// The first arrow back leads out as well, and so does the folder's crumb.
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "results", similar_listed) { return }
	expect_click(t, &f, "Back")
	if !until(t, &f, "the folder returns", browsing) { return }
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "results", similar_listed) { return }
	expect_shown(t, &f, "Similar sounds")
	crumb, found := alicorn.node_by_key(f.h.runtime, alicorn.key_u64(0xB000), .Button)
	testing.expect(t, found, "the folder's crumb")
	info, _ := alicorn.node_info(f.h.runtime, crumb)
	testing.expect_value(t, testui.click_at(&f.h, info.bounds.x+6, info.bounds.y+8), testui.Status.Ok)
	until(t, &f, "the folder returns", browsing)
}

far_row_loaded :: proc(app: ^App) -> bool {
	for row in app.window.entries { if row.name == "zz 260.wav" { return true } }
	return false
}

@(test)
test_program_returns_to_the_same_place_in_a_long_folder :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	for i in 0..<300 {
		path, _ := filepath.join({f.root, "Kicks", fmt.tprintf("zz %03d.wav", i)}, context.temp_allocator)
		write_tone(t, path, 100+f64(i), 0.05)
	}
	click_folder(t, &f, "Kicks")
	if !until(t, &f, "the folder opens", proc(app: ^App) -> bool { return app.state.total == 302 }) { return }
	far := f32(255)*ROW_HEIGHT
	_ = alicorn.scroll_region_set_offset(f.h.runtime, f.app.list_node, far)
	alicorn.invalidate_root(f.h.runtime, "the test scrolled")
	testing.expect(t, testui.refresh(&f.h) == .Ok, testui.hard_error_text(&f.h))
	if !until(t, &f, "the far rows load", far_row_loaded) { return }
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	if !explore(t, &f, "zz 260.wav") { return }
	settle(t, &f)
	testing.expect_value(t, alicorn.scroll_region_offset(f.h.runtime, f.app.list_node), 0)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "the folder returns", proc(app: ^App) -> bool { return !similar_open(app) && app.state.total == 302 }) { return }
	settle(t, &f)
	testing.expect_value(t, alicorn.scroll_region_offset(f.h.runtime, f.app.list_node), far)
	testing.expect_value(t, f.app.state.selected.name, "zz 260.wav")
	testing.expect(t, far_row_loaded(&f.app), "its row is there")
}

@(test)
test_program_settings_open_over_the_workspace_and_apply_at_once :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	deck := deck_bounds(&f)
	expect_click(t, &f, "Settings")
	settle(t, &f)
	drawer := bounds_of(t, &f, "settings-drawer", .Container)
	testing.expect(t, drawer.x+drawer.w == 1100 && drawer.w >= 360 && drawer.w <= 420, "it is at the right")
	testing.expect(t, drawer.y+drawer.h <= deck.y && deck_bounds(&f) == deck, "the deck stays in reach")
	expect_click(t, &f, "Loop sounds")
	testing.expect(t, settings_now(&f.app).loop_preview, "it applies before the backend answers")
	until(t, &f, "it is kept", proc(app: ^App) -> bool { return app.state.settings.loop_preview })

	// Empty places of the drawer are its own; those beside it close it.
	testing.expect_value(t, testui.click_at(&f.h, drawer.x+drawer.w/2, drawer.y+20), testui.Status.Ok)
	testing.expect(t, f.app.settings_open, "a press on the drawer keeps it")
	testing.expect_value(t, testui.click_at(&f.h, 500, drawer.y+drawer.h/2), testui.Status.Ok)
	testing.expect(t, !f.app.settings_open, "a press beside it closes it")
	testing.expect_value(t, f.app.state.selected_index, -1)

	// The keyboard opens it, goes into it, and comes back out.
	// The test driver has no comma key, so this is what its binding runs.
	settings_toggle(&f.app, f.h.runtime, from_keyboard=true)
	for _ in 0..<2 {
		alicorn.invalidate_root(f.h.runtime, "the settings opened")
		testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	}
	first, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string(SETTINGS_FIRST), .Checkbox)
	testing.expect(t, f.app.settings_open && first != 0 && alicorn.focused_node(f.h.runtime) == first, "the drawer has the keyboard")
	expect_click(t, &f, "Compact")
	until(t, &f, "rows shrink", proc(app: ^App) -> bool { return app.state.settings.density == "compact" })
	testing.expect_value(t, row_height(&f.app), 28)
	expect_click(t, &f, "Reduce motion")
	until(t, &f, "motion is reduced", proc(app: ^App) -> bool { return app.state.settings.reduce_motion })
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	testing.expect(t, !f.app.settings_open && !moving(&f) && exits(&f) == 0, "it closes without moving")
	gear, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string("settings-gear"), .Button)
	testing.expect_value(t, alicorn.focused_node(f.h.runtime), gear)
}

@(test)
test_map_fits_most_sounds_and_zooms_about_the_pointer :: proc(t: ^testing.T) {
	points: [40]Map_Point
	for &p, i in points { p = {index=i, attack_ms=2+f64(i)*0.2, tail_ms=100+f64(i)*8} }
	points[39].tail_ms = 60_000
	app := App{sound_map={points=points[:]}}
	range, ok := map_range(&app)
	testing.expect(t, ok && range.of[1][1] < 1000, "one long sound does not squeeze the rest")
	size := [2]f32{600, 400}
	far := map_place({}, range, map_shape_of(points[39]), size)
	testing.expect(t, far.shown && far.beyond.y == -1 && far.at.y == map_from(size).y, "it stands at the edge, marked")
	at := map_place({}, range, {attack_ms=5, tail_ms=200}, size).at
	view: Map_View
	map_zoom_to(&view, 3, (at-map_from(size))/map_inner(size))
	moved := map_place(view, range, {attack_ms=5, tail_ms=200}, size).at
	testing.expectf(t, abs(moved.x-at.x) < 0.5 && abs(moved.y-at.y) < 0.5, "%v moved to %v", at, moved)
	along := (moved.x-MAP_MARGIN)/map_inner(size).x
	testing.expect(t, abs(map_value(view, range, along, 0)-5) < 0.05, "the axis says what is there")
}

wheel :: proc(f: ^Library_Fixture, at: [2]f32, turn: f32, control := false) -> testui.Status {
	return testui.step(&f.h, testui.Input{kind=.Scroll, scroll={x=at.x, y=at.y, delta_y=turn, ticks_y=int(turn), modifiers={control=control}}})
}

// The test driver has no + or 0 key, so this is what their bindings run.
zoom_key :: proc(f: ^Library_Fixture, command: alicorn.Action_ID) {
	on_command(&f.app, ui.Application_Context(f.h.runtime), command)
	_ = testui.refresh(&f.h)
}

// Alicorn's delta_y is positive for a wheel turned away from the person, which
// its own tests check against SDL. That goes in, here and on the map.
@(test)
test_program_wheel_up_zooms_in :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	testing.expect_value(t, testui.press_key(&f.h, .Down), testui.Status.Ok)
	testing.expect_value(t, testui.press_key(&f.h, .Down), testui.Status.Ok)
	if !until(t, &f, "a waveform", waveform_ready) { return }
	seek, _ := alicorn.node_info(f.h.runtime, waveform_seek_node(f.h.runtime))
	b := seek.bounds
	level :: proc(f: ^Library_Fixture) -> f32 { return waveform_zoom_level(&f.app.waveform_view) }
	testing.expect_value(t, wheel(&f, {b.x+b.w*0.25, b.y+b.h/2}, 1, control=true), testui.Status.Ok)
	near := level(&f)
	testing.expectf(t, near > 1, "up goes in: %v", near)
	start, span := waveform_view_fraction(&f.app)
	testing.expect(t, abs(start+span*0.25-0.25) < 0.01, "what is under the pointer stays there")
	testing.expect_value(t, wheel(&f, {b.x+b.w*0.25, b.y+b.h/2}, -1, control=true), testui.Status.Ok)
	testing.expect(t, level(&f) < near, "down goes out")
	zoom_key(&f, COMMAND_ZOOM_IN)
	testing.expect(t, level(&f) > 1, "+ goes in")
	zoom_key(&f, COMMAND_ZOOM_FIT)
	testing.expect_value(t, level(&f), 1)

	expect_click(t, &f, "Find similar")
	until(t, &f, "it asks for an index", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" })
	send(&f.app, Command{op="index_sounds"})
	until(t, &f, "matches", similar_listed)
	if !until(t, &f, "the map", map_current) { return }
	settle(t, &f)
	area, _ := alicorn.node_info(f.h.runtime, map_node(f.h.runtime))
	m := area.bounds
	at := [2]f32{m.x+m.w/2, m.y+m.h/2}
	testing.expect_value(t, wheel(&f, at, 1), testui.Status.Ok)
	near = map_zoom(f.app.map_view)
	testing.expectf(t, near > 1, "up goes in on the map: %v", near)
	testing.expect_value(t, wheel(&f, at, -1), testui.Status.Ok)
	testing.expect(t, map_zoom(f.app.map_view) < near, "down goes out")

	// A corner with no sound near it: far enough in, all of them are elsewhere.
	map_zoom_to(&f.app.map_view, 20, {0.02, 0.02})
	corner := [2]f32{m.x+12, m.y+m.h/2}
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	if testing.expect(t, alicorn.canvas_target_at(f.h.runtime, map_node(f.h.runtime), corner-{m.x, m.y}) == 0, "an empty place") {
		for clicks in 1..=2 {
			event := alicorn.Pointer_Event{kind=.Down, x=corner.x, y=corner.y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=u8(clicks)}
			testing.expect_value(t, testui.step(&f.h, testui.Input{kind=.Pointer, pointer=event}), testui.Status.Ok)
			event.kind = .Up
			testing.expect_value(t, testui.step(&f.h, testui.Input{kind=.Pointer, pointer=event}), testui.Status.Ok)
			testing.expect_value(t, map_fitted(f.app.map_view), clicks == 2)
		}
	}
	zoom_key(&f, COMMAND_ZOOM_IN)
	testing.expect(t, map_zoom(f.app.map_view) > 1, "+ goes in")
	zoom_key(&f, COMMAND_ZOOM_FIT)
	testing.expect(t, map_fitted(f.app.map_view), "0 fits")
}

@(test)
test_program_stays_on_top_and_admits_when_it_cannot :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	testing.expect(t, !f.app.pinned && !testui.always_on_top(&f.h), "it is off to begin with")
	expect_click(t, &f, "Always on top")
	testing.expect(t, f.app.pinned && testui.always_on_top(&f.h), "the pin puts it on top")
	until(t, &f, "it is kept", proc(app: ^App) -> bool { return app.state.settings.always_on_top })
	testing.expect_value(t, testui.press_key(&f.h, .P, primary=true, shift=true), testui.Status.Ok)
	testing.expect(t, !f.app.pinned && !testui.always_on_top(&f.h), "the shortcut turns it off")
	until(t, &f, "that is kept", proc(app: ^App) -> bool { return !app.state.settings.always_on_top })

	testui.refuse_always_on_top(&f.h)
	expect_click(t, &f, "Always on top")
	testing.expect(t, !f.app.pinned && f.app.pin_refused, "a refusal is not shown as pinned")
	pin := testui.find(&f.h, {name="Always on top", match_name=true})
	testing.expect(t, pin.match == .Unique && alicorn.semantic_states_has(pin.element.states, .Disabled), "and cannot be asked again")
	testui.destroy_find_result(&pin)
	until(t, &f, "the wish is kept", proc(app: ^App) -> bool { return app.state.settings.always_on_top })
	testing.expect(t, !f.app.pinned, "still not")
	expect_click(t, &f, "Settings")
	settle(t, &f)
	expect_shown(t, &f, PIN_REFUSED)
}

@(test)
test_program_lists_the_files_it_could_not_read :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	broken, _ := filepath.join({f.root, "Kicks", "broken.wav"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(broken, "RIFF, but not really a sound") == nil, "a broken file")
	if !until(t, &f, "the folder lists", browsing) { return }
	send(&f.app, Command{op="index_sounds"})
	until(t, &f, "the index is there", proc(app: ^App) -> bool { return app.state.indexing.report.failed == 1 })
	expect_click(t, &f, "Settings")
	settle(t, &f)
	testing.expect_value(t, len(f.app.state.indexing.report.unreadable), 0)
	row, found := alicorn.node_by_key(f.h.runtime, alicorn.key_string("settings-report-failed"), .Button)
	if !testing.expect(t, found, "the count leads somewhere") { return }
	_ = alicorn.focus(f.h.runtime, row)
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	until(t, &f, "the files are named", proc(app: ^App) -> bool { return len(app.state.indexing.report.unreadable) == 1 })
	expect_click(t, &f, "broken.wav")
	until(t, &f, "its folder opens", proc(app: ^App) -> bool { return app.state.selected.name == "broken.wav" })
	testing.expect(t, !f.app.settings_open && !f.app.settings_unreadable, "the drawer made way")
}

@(test)
test_wide_windows_give_waveforms_the_room :: proc(t: ^testing.T) {
	for pair in ([?][2]f32{{360, 360}, {480, 380}, {800, 380}, {1280, 384}, {1440, 432}, {1920, 520}, {3840, 520}}) {
		testing.expect_value(t, settings_width(pair[0], 1), pair[1])
	}
	app := App{}
	for width in ([?]f32{700, 1100, 1700, 2200}) {
		app.workspace.list = width
		c := result_columns(&app, 1)
		name := width-2*ROW_PADDING-alicorn.SCROLLBAR_THICKNESS-c.lead_width-STAR_WIDTH-2*ROW_GAP-c.format_width-c.length_width-2*ROW_GAP-c.shape_width
		testing.expectf(t, name >= 200 && name <= NAME_MOST+1, "%v wide: a name of %v and a waveform of %v", width, name, c.shape_width)
	}
}

// fixture_add writes more sounds into the library and lists it again.
fixture_add :: proc(t: ^testing.T, f: ^Library_Fixture, names: []string, seconds: []f64, decay: f64) -> bool {
	for name, i in names {
		path, _ := filepath.join({f.root, name}, context.temp_allocator)
		write_tone(t, path, 90, seconds[i], decay)
	}
	send(&f.app, Command{op="open", path=f.root})
	start := time.tick_now()
	for f.app.state.total != 3+len(names) || f.app.state.scanning {
		if time.tick_since(start) > 10*time.Second { return testing.expect(t, false, "the added sounds never listed") }
		if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(2*time.Millisecond) }
	}
	return testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
}

@(test)
test_program_views_the_file_the_sound_and_a_selection :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	// Down by 60 dB after 0.12 s, and silent for the rest of the second.
	if !fixture_add(t, &f, {"short in long.wav", "short in longer.wav"}, {1, 2}, 60) { return }
	select_row_by_name(t, &f, "short in long.wav")
	loaded :: proc(app: ^App) -> bool {
		return waveform_ready(app) && app.waveform.file == app.state.selected.path && app.state.playback.sound_end > 0
	}
	if !until(t, &f, "the waveform loads", loaded) { return }
	app := &f.app
	testing.expect_value(t, waveform_zoom_level(&app.waveform_view), 1)
	end := app.state.playback.sound_end
	testing.expectf(t, end > 0.08 && end < 0.2, "the sound ends at %v", end)

	expect_click(t, &f, "View the sound")
	start, span := waveform_visible_interval(app)
	testing.expectf(t, start == 0 && start+span > end && start+span < end*1.15, "%v and %v on show a sound of %v", start, span, end)
	testing.expect(t, wave_focused(app, .Sound) && !wave_focused(app, .File))
	// It stays in force for the next sound, which is fitted in its own way.
	select_row_by_name(t, &f, "short in longer.wav")
	if !until(t, &f, "the next loads", loaded) { return }
	start, span = waveform_visible_interval(app)
	testing.expectf(t, start == 0 && span < 0.25, "%v s of the next one", span)

	// A drag with Shift selects, and neither seeks nor plays.
	expect_click(t, &f, "View the file")
	settle(t, &f)
	info: alicorn.Node_Info
	{
		found := testui.find(&f.h, {name="Waveform position", match_name=true})
		defer testui.destroy_find_result(&found)
		if !testing.expect_value(t, found.match, testui.Find_Match.Unique) { return }
		info.bounds = found.element.bounds
	}
	b := info.bounds
	y := b.y+b.h/2
	drag :: proc(f: ^Library_Fixture, kind: alicorn.Pointer_Kind, x, y: f32, shift: bool) -> testui.Status {
		return testui.step(&f.h, testui.Input{kind=.Pointer, pointer=alicorn.Pointer_Event{
			kind=kind, x=x, y=y, button=0 if kind == .Move else alicorn.POINTER_BUTTON_PRIMARY, click_count=1, modifiers={shift=shift}}})
	}
	before := waveform_position(app)
	testing.expect_value(t, drag(&f, .Down, b.x+b.w*0.5, y, true), testui.Status.Ok)
	testing.expect_value(t, drag(&f, .Move, b.x+b.w*0.35, y, true), testui.Status.Ok)
	testing.expect_value(t, drag(&f, .Up, b.x+b.w*0.25, y, true), testui.Status.Ok)
	range := app.waveform_view.range
	testing.expectf(t, abs(range[0]-0.5) < 0.02 && abs(range[1]-1) < 0.02, "selected %v", range)
	testing.expect_value(t, waveform_position(app), before)
	testing.expect_value(t, app.error, "")
	expect_click(t, &f, "View the selection")
	start, span = waveform_visible_interval(app)
	testing.expectf(t, abs(start-range[0]) < 0.01 && abs(span-(range[1]-range[0])) < 0.01, "%v and %v on", start, span)
	// The test driver has no key for them, so this is what \ and [ run.
	range_command(app, COMMAND_RANGE_CLEAR)
	testing.expect(t, app.waveform_view.range == {} && wave_focused(app, .File), "nothing is selected, and the file shows")
	waveform_seek(app, 0.6, true)
	range_command(app, COMMAND_RANGE_START)
	range = app.waveform_view.range
	testing.expectf(t, abs(range[0]-1.2) < 0.03 && range[1] == app.waveform.start+app.waveform.duration, "selected %v", range)
	select_row_by_name(t, &f, "short in long.wav")
	if !until(t, &f, "the first loads again", loaded) { return }
	testing.expect(t, app.waveform_view.range == {}, "a selection stays with its file")
}

@(test)
test_program_measures_the_map_by_other_qualities :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	if !until(t, &f, "the map is measured", map_current) { return }
	expect_click(t, &f, "Measure across: Attack")
	expect_click(t, &f, "Brightness")
	testing.expect_value(t, map_axes(&f.app), [2]Map_Axis{.Brightness, .Tail})
	range, _ := map_range(&f.app)
	size := [2]f32{600, 400}
	reference := map_place({}, range, f.app.state.similar.reference_shape, size).at
	testing.expectf(t, abs(f.app.state.similar.reference_shape.brightness_hz-2400) < 60, "%v Hz", f.app.state.similar.reference_shape.brightness_hz)
	for p in f.app.sound_map.points {
		testing.expect(t, map_place({}, range, map_shape_of(p), size).at.x < reference.x, "brighter is further right")
	}
	// The axes always differ: taking the other's measurement gives it this one's.
	expect_click(t, &f, "Measure up: Tail")
	expect_click(t, &f, "Brightness")
	testing.expect_value(t, map_axes(&f.app), [2]Map_Axis{.Tail, .Brightness})
	expect_click(t, &f, "Measure up: Brightness")
	expect_click(t, &f, "Low end")
	testing.expect_value(t, map_axes(&f.app), [2]Map_Axis{.Tail, .Low})
}

// When the map measures something else, 5,000 sounds go to their new places without a
// description of the window, and all that belongs to one goes with it.
@(test)
test_program_moves_the_sounds_of_the_map_to_their_new_places :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	if !until(t, &f, "the map is measured", map_current) { return }
	app, rt := &f.app, f.h.runtime
	own := app.sound_map.points
	many := make([]Map_Point, 5000)
	defer delete(many)
	defer app.sound_map.points = own
	copy(many, own)
	for i in len(own)..<len(many) {
		p := &many[i]
		p^ = own[0]
		p.index = 100_000+i
		p.path = fmt.tprintf("made/%d.wav", i)
		p.id = p.path
		p.attack_ms = 1+f64((i*73)%997)
		p.tail_ms = 10+f64((i*41)%1999)
		p.brightness_hz = 100+f64((i*59)%7001)
	}
	app.sound_map.points = many
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	settle(t, &f)
	node := map_node(rt)
	info, _ := alicorn.node_info(rt, node)
	size := [2]f32{info.bounds.w, info.bounds.h}
	seen :: proc(app: ^App, rt: ^alicorn.Runtime, path: string, shape: Map_Shape, size: [2]f32) -> [2]f32 {
		range, _ := map_range(app)
		offset, _ := alicorn.canvas_part_offset(rt, map_node(rt), map_part_of(path))
		return map_place(app.map_view, range, shape, size).at+offset
	}
	probe := many[1234]
	before := seen(app, rt, probe.path, map_shape_of(probe), size)
	reference := strings.clone(app.state.similar.reference)
	defer delete(reference)
	a_before := seen(app, rt, reference, app.state.similar.reference_shape, size)
	map_axis_choose(app, 0, .Brightness)
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	near :: proc(a, b: [2]f32, by: f32) -> bool { return abs(a.x-b.x) <= by && abs(a.y-b.y) <= by }
	testing.expect(t, near(seen(app, rt, probe.path, map_shape_of(probe), size), before, 0.05), "it starts from where it was")
	testing.expect(t, near(seen(app, rt, reference, app.state.similar.reference_shape, size), a_before, 0.05), "and so does A")
	epoch := f.h.description_epoch
	testing.expect_value(t, testui.advance_time(&f.h, 64*time.Millisecond), testui.Status.Ok)
	testing.expect(t, alicorn.canvas_moving(rt, node))
	testing.expect_value(t, f.h.description_epoch, epoch)
	// Its ring and its name are with A.
	marks, _ := alicorn.node_by_key(rt, alicorn.key_string("sound-map-marks"), .Custom_Surface)
	of_sounds, _ := alicorn.canvas_part_offset(rt, node, map_part_of(reference))
	of_marks, _ := alicorn.canvas_part_offset(rt, marks, map_part_of(reference))
	testing.expectf(t, near(of_sounds, of_marks, 0.05), "A %v and its ring %v", of_sounds, of_marks)
	// Another change goes on from there, and a press means the sound that is seen.
	halfway := seen(app, rt, probe.path, map_shape_of(probe), size)
	map_axis_choose(app, 1, .Attack)
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	at := seen(app, rt, probe.path, map_shape_of(probe), size)
	testing.expectf(t, near(at, halfway, 0.05), "%v, not %v", at, halfway)
	found, ok := map_target_point(app, alicorn.canvas_target_at(rt, node, at))
	testing.expect(t, ok && near(seen(app, rt, found.path, map_shape_of(found), size), at, 0.05), "the pointer means what is seen there")
	settle(t, &f)
	testing.expect(t, !alicorn.canvas_moving(rt, node))
	// A hand is followed at once.
	map_zoom_to(&app.map_view, 2)
	app.map_view.by_hand = true
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	testing.expect(t, !alicorn.canvas_moving(rt, node), "nothing lags behind a wheel")
}

@(test)
test_program_spreads_a_crowd_and_puts_it_back :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	names := []string{"twin 1.wav", "twin 2.wav", "twin 3.wav", "twin 4.wav", "twin 5.wav"}
	if !fixture_add(t, &f, names, {0.4, 0.401, 0.402, 0.403, 0.404}, 30) { return }
	if !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	if !until(t, &f, "the map is measured", map_current) { return }
	app, rt := &f.app, f.h.runtime
	info, _ := alicorn.node_info(rt, map_node(rt))
	size := [2]f32{info.bounds.w, info.bounds.h}
	place :: proc(app: ^App, name: string, size: [2]f32) -> [2]f32 {
		range, _ := map_range(app)
		for p in app.sound_map.points { if p.name == name { return map_place(app.map_view, range, map_shape_of(p), size).at } }
		return {}
	}
	at := place(app, "twin 3.wav", size)
	rest :: proc(t: ^testing.T, f: ^Library_Fixture, at: [2]f32) {
		testing.expect_value(t, pointer(f, .Move, at.x, at.y), testui.Status.Ok)
		testing.expect_value(t, testui.advance_time(&f.h, 400*time.Millisecond), testui.Status.Ok)
	}
	origin := [2]f32{info.bounds.x, info.bounds.y}
	rest(t, &f, origin+at)
	testing.expect(t, !app.map_spread.open, "it is on trial, and off")
	testing.expect_value(t, pointer(&f, .Move, origin.x+4, origin.y+4), testui.Status.Ok)
	s := settings_now(app)
	s.spread_map = true
	settings_send(app, s)
	if !until(t, &f, "the trial is on", proc(app: ^App) -> bool { return app.state.settings.spread_map }) { return }
	rest(t, &f, origin+at)
	crowd := app.map_spread
	if !testing.expectf(t, crowd.open && crowd.count == 5 && crowd.more == 0, "%v of them spread", crowd.count) { return }
	testing.expect(t, map_spread_spots(app, crowd, size) == map_spread_spots(app, crowd, size), "always in the same places")
	spots := map_spread_spots(app, crowd, size)
	for a, i in spots[:crowd.count] {
		testing.expect(t, a.x > 0 && a.y > 0 && a.x < size.x && a.y < size.y, "all are on the map")
		for b in spots[:i] { d := a-b; testing.expect(t, d.x*d.x+d.y*d.y > 30*30, "each has room to be pressed") }
	}
	// Going to one moves none of them, and pressing it chooses it.
	target := app.sound_map.points[crowd.members[4]]
	name := strings.clone(target.name, context.temp_allocator)
	rest(t, &f, origin+spots[4])
	testing.expect_value(t, app.map_hover, target.rank)
	testing.expect(t, app.map_spread.open && app.map_spread.middle == crowd.middle)
	testing.expect_value(t, pointer(&f, .Down, origin.x+spots[4].x, origin.y+spots[4].y), testui.Status.Ok)
	testing.expect_value(t, pointer(&f, .Up, origin.x+spots[4].x, origin.y+spots[4].y), testui.Status.Ok)
	wait_selected(t, &f, name)
	// Leaving puts it back; the sounds were never anywhere else.
	testing.expect_value(t, pointer(&f, .Move, info.bounds.x+4, info.bounds.y+4), testui.Status.Ok)
	testing.expect(t, !app.map_spread.open)
	testing.expect_value(t, place(app, "twin 3.wav", size), at)
}

// With the keyboard on the map, the arrows go to the sound that lies that way.
@(test)
test_program_map_is_used_by_keyboard_and_dragged :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	if !until(t, &f, "the map is measured", map_current) { return }
	settle(t, &f)
	app, rt := &f.app, f.h.runtime
	info, _ := alicorn.node_info(rt, map_node(rt))
	size := [2]f32{info.bounds.w, info.bounds.h}
	place :: proc(app: ^App, index: i64, size: [2]f32) -> [2]f32 {
		range, _ := map_range(app)
		for p in app.sound_map.points { if i64(p.index) == index { return map_place(app.map_view, range, map_shape_of(p), size).at } }
		return {}
	}
	// Start from the one farthest to the left.
	start := app.sound_map.points[0]
	for p in app.sound_map.points { if place(app, i64(p.index), size).x < place(app, i64(start.index), size).x { start = p } }
	select_row_by_name(t, &f, strings.clone(start.name, context.temp_allocator))
	testing.expect(t, alicorn.focus(rt, map_node(rt)), "the map is a Tab stop")
	before := app.state.selected_index
	from := place(app, before, size)
	testing.expect_value(t, testui.press_key(&f.h, .Right), testui.Status.Ok)
	for _ in 0..<400 {
		if app.state.selected_index != before { break }
		if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(5*time.Millisecond) }
	}
	testing.expect(t, app.state.selected_index != before && place(app, app.state.selected_index, size).x > from.x, "to the right")
	testing.expect_value(t, alicorn.focused_node(rt), map_node(rt))

	// A drag moves it, and Escape puts it back.
	corner := [2]f32{info.bounds.x+12, info.bounds.y+size.y/2}
	center := app.map_view.center
	testing.expect_value(t, pointer(&f, .Down, corner.x, corner.y), testui.Status.Ok)
	testing.expect_value(t, pointer(&f, .Move, corner.x+60, corner.y), testui.Status.Ok)
	testing.expect(t, app.map_view.panning && app.map_view.center.x < center.x, "it follows the hand")
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	testing.expect(t, app.map_view.center == center && !app.map_view.panning && app.state.similar.listed, "and is where it was")
	testing.expect_value(t, pointer(&f, .Up, corner.x+60, corner.y), testui.Status.Ok)
	testing.expect(t, app.map_view.center == center)
}

// A and B can always be found, and the map moves only when it is asked to.
@(test)
test_program_map_always_shows_the_way_to_a_and_b :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	if !until(t, &f, "the map is measured", map_current) { return }
	select_row_by_name(t, &f, "low one.wav")
	settle(t, &f)
	app, rt := &f.app, f.h.runtime
	info, _ := alicorn.node_info(rt, map_node(rt))
	origin, size := [2]f32{info.bounds.x, info.bounds.y}, [2]f32{info.bounds.w, info.bounds.h}
	key :: proc(rt: ^alicorn.Runtime, name: string) -> bool { _, found := alicorn.node_by_key(rt, alicorn.key_string(name), .Button); return found }
	pair := map_pair(app, size)
	testing.expect(t, pair.a.exists && pair.b.exists && !pair.a.away && !pair.b.away && pair.joined, "both show at first")
	testing.expect(t, !key(rt, "map-away-a") && !key(rt, "map-away-b"))

	// Far in on B, A is at the edge, and its key brings it back at the same zoom.
	for map_zoom(app.map_view) < 12 { testing.expect_value(t, wheel(&f, origin+pair.b.at, 3), testui.Status.Ok) }
	pair = map_pair(app, size)
	testing.expect(t, pair.a.away && !pair.b.away && key(rt, "map-away-a") && !key(rt, "map-away-b"), "A is away")
	zoom := map_zoom(app.map_view)
	expect_click(t, &f, "Show A on the map")
	settle(t, &f)
	pair = map_pair(app, size)
	testing.expect(t, !pair.a.away && pair.b.away && map_zoom(app.map_view) == zoom, "now A shows and B is away")
	testing.expect_value(t, alicorn.focused_node(rt), app.list_node)
	expect_click(t, &f, "Show B on the map")
	settle(t, &f)
	testing.expect(t, !map_pair(app, size).b.away, "and B again")

	// Another ranking of the same sounds, or another choice, leaves the map there.
	view, range := app.map_view, map_range(app) or_else {}
	expect_click(t, &f, "Attack")
	if !until(t, &f, "it is ranked by attack", proc(app: ^App) -> bool { return similar_listed(app) && app.state.similar.part == "attack" && map_current(app) }) { return }
	select_row_by_name(t, &f, "low two.wav")
	settle(t, &f)
	testing.expect(t, app.map_view.center == view.center && app.map_view.zoom == view.zoom && (map_range(app) or_else {}) == range, "it did not move")

	// Shift+F shows both, and so does the line between them when pressed twice.
	testing.expect_value(t, testui.press_key(&f.h, .F, shift=true), testui.Status.Ok)
	settle(t, &f)
	pair = map_pair(app, size)
	testing.expect(t, !pair.a.away && !pair.b.away && pair.joined && !map_fitted(app.map_view), "both show")
	testing.expect_value(t, app.state.favorite_count, 0)
	framed := app.map_view
	expect_click(t, &f, "Zoom the map in")
	pair = map_pair(app, size)
	if testing.expect(t, pair.joined) {
		at := origin+(pair.from+pair.to)/2
		selected := app.state.selected_index
		for clicks in 1..=2 {
			event := alicorn.Pointer_Event{kind=.Down, x=at.x, y=at.y, button=alicorn.POINTER_BUTTON_PRIMARY, click_count=u8(clicks)}
			testing.expect_value(t, testui.step(&f.h, testui.Input{kind=.Pointer, pointer=event}), testui.Status.Ok)
			event.kind = .Up
			testing.expect_value(t, testui.step(&f.h, testui.Input{kind=.Pointer, pointer=event}), testui.Status.Ok)
		}
		testing.expect(t, abs(app.map_view.zoom-framed.zoom) < 0.001 && !map_fitted(app.map_view), "the line fits the two")
		testing.expect_value(t, app.state.selected_index, selected)
	}
	expect_click(t, &f, "Fit the map")
	testing.expect(t, map_fitted(app.map_view), "Fit shows them all")
	expect_click(t, &f, "Fit the comparison")
	testing.expect(t, !map_fitted(app.map_view))
}

@(test)
test_program_volume_is_typed_in_decibels :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_click(t, &f, "Volume in decibels")
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	testing.expect(t, f.app.volume_field.editing, "Return opens it for typing")
	testing.expect_value(t, testui.press_key(&f.h, .A, primary=true), testui.Status.Ok)
	testing.expect_value(t, testui.type_text(&f.h, "-6 dB"), testui.Status.Ok)
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	if !until(t, &f, "the volume is halved", proc(app: ^App) -> bool { return abs(app.state.volume-0.501) < 0.001 }) { return }
	testing.expect(t, abs(volume_db(f.app.state.volume)+6) < 0.01)
	testing.expect(t, volume_gain(volume_db(0)) == 0 && volume_gain(0) == 1, "silence and full are exact")
}

@(test)
test_program_selection_is_typed_in_milliseconds :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_click(t, &f, "bright.wav")
	if !until(t, &f, "the waveform loads", waveform_ready) { return }
	length := f.app.waveform.duration
	range_set(&f.app, 0, length/2)
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	for step in ([]struct { name, text: string }{{"Selection end", "40ms"}, {"Selection start", "0.01 s"}}) {
		expect_click(t, &f, step.name)
		testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
		testing.expect_value(t, testui.press_key(&f.h, .A, primary=true), testui.Status.Ok)
		testing.expect_value(t, testui.type_text(&f.h, step.text), testui.Status.Ok)
		testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	}
	range := f.app.waveform_view.range
	testing.expectf(t, abs(range[0]-0.01) < 1e-6 && abs(range[1]-0.04) < 1e-6, "the selection is %v", range)
}

bright_drawn :: proc(app: ^App) -> bool {
	for row in app.window.entries {
		if row.name == "bright.wav" { return len(row.thumbnail) > 0 && waveform_ready(app) }
	}
	return false
}

// The reference's waveform goes from its row to the comparison, and back.
@(test)
test_program_reference_waveform_travels_to_the_comparison :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	travels :: proc(f: ^Library_Fixture) -> int { return len(f.h.runtime.motion_travel.travels) if f.h.runtime.motion_travel != nil else 0 }
	select_row_by_name(t, &f, "bright.wav")
	if !until(t, &f, "the waveforms arrive", bright_drawn) { return }
	settle(t, &f)
	testing.expect_value(t, testui.press_key(&f.h, .S), testui.Status.Ok)
	if !until(t, &f, "the workspace opens", proc(app: ^App) -> bool { return app.state.similar.listed }) { return }
	if !f.app.workspace.beside { testing.expect(t, false, "the window is wide enough for the comparison"); return }
	testing.expect(t, travels(&f) > 0, "the waveform is on its way")
	if !until(t, &f, "it has answered", proc(app: ^App) -> bool { return app.state.similar.status == "not_indexed" }) { return }
	settle(t, &f)
	testing.expect_value(t, travels(&f), 0)
	close_similar(&f.app)
	if !until(t, &f, "the folder is back", browsing) { return }
	testing.expect(t, travels(&f) > 0, "and goes back to its row")
	settle(t, &f)
	testing.expect_value(t, travels(&f), 0)
}

// B, made the reference, goes from its own place to that of A.
@(test)
test_program_match_travels_when_it_becomes_the_reference :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) || !explore(t, &f, "bright.wav") { return }
	select_row_by_name(t, &f, "low one.wav")
	if !until(t, &f, "B is drawn", proc(app: ^App) -> bool {
		_, b := comparison_sides(app)
		return b.name == "low one.wav" && len(b.peaks) > 0
	}) { return }
	settle(t, &f)
	use_match(&f.app)
	if !until(t, &f, "B is the reference", proc(app: ^App) -> bool {
		a, _ := comparison_sides(app)
		return similar_listed(app) && a.name == "low one.wav" && len(a.peaks) > 0
	}) { return }
	travels := f.h.runtime.motion_travel.travels[:]
	identity := sound_identity(f.app.state.similar.reference)
	found := false
	for travel in travels { found ||= f.h.runtime.motion_travel.entries[travel.node].identity == identity }
	testing.expect(t, found, "its waveform is on the way to A")
	settle(t, &f)
}

// drag_from presses at a place, moves by so much, and lets go. It returns what was
// dragged out, or nothing.
@(private="file")
drag_from :: proc(t: ^testing.T, f: ^Library_Fixture, at: [2]f32, by: f32) -> string {
	for path in f.h.window.app.dragged { delete(path, f.h.window.app.allocator) }
	clear(&f.h.window.app.dragged)
	testing.expect_value(t, pointer(f, .Move, at.x, at.y), testui.Status.Ok)
	testing.expect_value(t, pointer(f, .Down, at.x, at.y), testui.Status.Ok)
	testing.expect_value(t, pointer(f, .Move, at.x+by, at.y), testui.Status.Ok)
	testing.expect_value(t, pointer(f, .Up, at.x+by, at.y), testui.Status.Ok)
	files := testui.dragged_files(&f.h)
	return filepath.base(files[0]) if len(files) == 1 else ""
}

// A sound can be dragged into another application from wherever it is shown. That
// neither chooses nor plays it, and a press that hardly moves still does.
@(test)
test_program_drags_a_sound_out_from_wherever_it_is_shown :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	if !explore(t, &f, "bright.wav") { return }
	if !until(t, &f, "the map is measured", map_current) { return }
	settle(t, &f)
	app, rt := &f.app, f.h.runtime
	row_of :: proc(f: ^Library_Fixture, index: i64) -> (at: [2]f32, name: string) {
		for entry in f.app.window.entries {
			if i64(entry.index) != index { continue }
			node, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_string(entry.id), .Button)
			info, _ := alicorn.node_info(f.h.runtime, node)
			b := info.bounds
			return {b.x+b.w*0.4, b.y+b.h/2}, strings.clone(entry.name, context.temp_allocator)
		}
		return
	}
	chosen := app.state.selected_index
	other := i64(1) if chosen == 0 else 0
	at, name := row_of(&f, other)
	testing.expect_value(t, drag_from(t, &f, at, 20), name)
	testing.expect_value(t, app.state.selected_index, chosen)
	testing.expect_value(t, app.state.playback.status == "playing", false)
	testing.expect_value(t, drag_from(t, &f, at, 3), "")
	wait_selected(t, &f, name)
	settle(t, &f)

	// Both sides, and the name in the deck.
	for key in ([]string{"side-a", "side-b"}) {
		b := bounds_of(t, &f, key, .Container)
		wanted := app.state.similar.reference if key == "side-a" else app.state.selected.path
		testing.expect_value(t, drag_from(t, &f, {b.x+b.w/2, b.y+b.h-12}, 20), filepath.base(wanted))
	}
	title := bounds_of(t, &f, "audition-track-name", .Text)
	testing.expect(t, len(drag_from(t, &f, {title.x+4, title.y+title.h/2}, 20)) > 0, "the deck")

	// On the map a sound is dragged out, and the ground moves the map.
	info, _ := alicorn.node_info(rt, map_node(rt))
	origin, size := [2]f32{info.bounds.x, info.bounds.y}, [2]f32{info.bounds.w, info.bounds.h}
	range, _ := map_range(app)
	place := map_place(app.map_view, range, map_shape_of(app.sound_map.points[1]), size).at
	expected, near := map_target_point(app, alicorn.canvas_target_at(rt, map_node(rt), place))
	name = strings.clone(expected.name, context.temp_allocator)
	center, selected := app.map_view.center, app.state.selected_index
	testing.expect(t, near)
	testing.expect_value(t, drag_from(t, &f, origin+place, 20), name)
	testing.expect(t, app.map_view.center == center && !app.map_view.pressed && app.state.selected_index == selected, "nothing else came of it")
	testing.expect_value(t, drag_from(t, &f, origin+{12, size.y/2}, 40), "")
	testing.expect(t, app.map_view.center != center, "the ground moves the map")

	// What lies under the settings is out of reach.
	b := bounds_of(t, &f, "side-b", .Container)
	expect_click(t, &f, "Settings")
	settle(t, &f)
	drawer := bounds_of(t, &f, "settings-drawer", .Container)
	spot := [2]f32{b.x+b.w/2, b.y+b.h-12}
	if testing.expect(t, spot.x > drawer.x && spot.y > drawer.y && spot.y < drawer.y+drawer.h) {
		testing.expect_value(t, drag_from(t, &f, spot, 20), "")
	}

	// A file that went away says so, and the next press takes that back.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	settle(t, &f)
	testui.set_file_drag_outcome(&f.h, .Failed)
	at, _ = row_of(&f, other)
	_ = drag_from(t, &f, at, 20)
	expect_shown(t, &f, "That file could not be dragged out; it may have been moved or deleted")
}

tab_bounds :: proc(f: ^Library_Fixture, id: u64) -> alicorn.Rect {
	node, _ := alicorn.node_by_key(f.h.runtime, alicorn.key_u64(id), .Button)
	info, _ := alicorn.node_info(f.h.runtime, node)
	return info.bounds
}

// tab_order is the tabs as they stand in the strip, from the left.
tab_order :: proc(f: ^Library_Fixture) -> (ids: [3]u64) {
	for tab, index in f.app.state.tabs { if index < 3 { ids[index] = tab.id } }
	for i in 0..<3 { for j in i+1..<3 {
		if tab_bounds(f, ids[j]).x < tab_bounds(f, ids[i]).x { ids[i], ids[j] = ids[j], ids[i] }
	} }
	return
}

// The others make room while a tab is dragged, and the order stays as it was shown
// from the drop on. Over its own slot a tab stays where it is.
@(test)
test_program_tabs_make_room_for_the_one_that_is_dragged :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	expect_click(t, &f, "New tab")
	if !until(t, &f, "two tabs", proc(app: ^App) -> bool { return len(app.state.tabs) == 2 }) { return }
	expect_click(t, &f, "New tab")
	if !until(t, &f, "three tabs", proc(app: ^App) -> bool { return len(app.state.tabs) == 3 }) { return }
	settle(t, &f)
	order := tab_order(&f)
	a, b, c := order[0], order[1], order[2]
	from, slot := tab_bounds(&f, a), tab_bounds(&f, b)
	y, x := from.y+from.h/2, from.x+20
	half := slot.w/2
	Ok :: testui.Status.Ok

	// To the far half of B, which goes to the first place. It slides there.
	testing.expect_value(t, pointer(&f, .Move, x, y), Ok)
	testing.expect_value(t, pointer(&f, .Down, x, y), Ok)
	testing.expect_value(t, pointer(&f, .Move, slot.x+10, y), Ok)
	testing.expect_value(t, tab_order(&f), [3]u64{a, b, c})
	before := testui.moment(&f.h)
	testing.expect_value(t, pointer(&f, .Move, slot.x+half+10, y), Ok)
	testing.expect_value(t, tab_order(&f), [3]u64{b, a, c})
	testui.expect_no_jump(t, &f.h, 1, since=&before)
	testui.moment_destroy(&before)
	testing.expect(t, alicorn.motion_activity(f.h.runtime).active_owners > 0, "B is on its way")
	testui.expect_no_jump(t, &f.h, 90, during=200*time.Millisecond)

	// Small movements over its own slot change nothing.
	for dx in ([]f32{half+12, half-5, half+5, half+40}) {
		testing.expect_value(t, pointer(&f, .Move, slot.x+dx, y), Ok)
		testing.expect_value(t, tab_order(&f), [3]u64{b, a, c})
	}
	// Back to the start, and then to the end.
	testing.expect_value(t, pointer(&f, .Move, from.x+10, y), Ok)
	testing.expect_value(t, tab_order(&f), [3]u64{a, b, c})
	last := tab_bounds(&f, c)
	testing.expect_value(t, pointer(&f, .Move, last.x+last.w-10, y), Ok)
	testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})

	// The drop is over the slot of A itself. Nothing goes back while the backend answers.
	testing.expect_value(t, pointer(&f, .Up, last.x+last.w-10, y), Ok)
	testing.expect_value(t, f.app.state.tabs[0].id, a)
	testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
	settle(t, &f)
	testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
	until(t, &f, "the order is kept", proc(app: ^App) -> bool { return app.state.last_request_id >= app.tab_drop.request })
	testing.expect_value(t, f.app.state.tabs[2].id, a)
	testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
	testing.expect_value(t, alicorn.motion_activity(f.h.runtime).active_owners, 0)

	// A tab that was shown elsewhere is chosen by where it is.
	testing.expect_value(t, pointer(&f, .Down, x, y), Ok)
	testing.expect_value(t, pointer(&f, .Up, x, y), Ok)
	if f.app.state.active_tab != b { until(t, &f, "B is chosen", proc(app: ^App) -> bool { return app.state.active_tab == app.state.tabs[0].id }) }

	// Away from the strip, or with Escape, the tabs go back and nothing is asked for.
	for escape in ([]bool{false, true}) {
		sent := f.app.next_diagnostic_request_id
		testing.expect_value(t, pointer(&f, .Down, x, y), Ok)
		testing.expect_value(t, pointer(&f, .Move, slot.x+half+10, y), Ok)
		testing.expect_value(t, tab_order(&f), [3]u64{c, b, a})
		if escape {
			testing.expect_value(t, testui.press_key(&f.h, .Escape), Ok)
			testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
			_ = pointer(&f, .Up, slot.x+half+10, y)
		} else {
			testing.expect_value(t, pointer(&f, .Move, slot.x+half, y+300), Ok)
			testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
			testing.expect_value(t, pointer(&f, .Up, slot.x+half, y+300), Ok)
		}
		settle(t, &f)
		testing.expect_value(t, tab_order(&f), [3]u64{b, c, a})
		testing.expect_value(t, f.app.next_diagnostic_request_id, sent)
	}
}

@(test)
test_paths_leave_the_application_as_people_write_them :: proc(t: ^testing.T) {
	testing.expect_value(t, path_plain(`\\?\C:\a\kick.wav`), `C:\a\kick.wav`)
	testing.expect_value(t, path_plain(`\\?\UNC\server\a.wav`), `\\server\a.wav`)
	testing.expect_value(t, path_plain(`\\?\Volume{1}\a.wav`), `\\?\Volume{1}\a.wav`)
	testing.expect_value(t, path_plain("/home/a.wav"), "/home/a.wav")
}

// Turning a change round goes on from what is on screen, without a jump, and it comes
// to rest with nothing left to wait for.
@(test)
test_program_settings_turn_back_without_a_jump :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	settle(t, &f)
	expect_click(t, &f, "Settings")
	testui.expect_no_jump(t, &f.h, 90, during=70*time.Millisecond)
	for _ in 0..<3 {
		midway := testui.moment(&f.h)
		defer testui.moment_destroy(&midway)
		if f.app.settings_open { _ = testui.press_key(&f.h, .Escape) } else { expect_click(t, &f, "Settings") }
		testui.expect_no_jump(t, &f.h, 1, since=&midway)
		testui.expect_no_jump(t, &f.h, 90, during=40*time.Millisecond)
	}
	testui.expect_settled(t, &f.h, within=1*time.Second)
}

// Drawn around with Shift, sounds are picked: the list has only those, until Escape.
// Without a pointer it is what lies within a number of the chosen one.
@(test)
test_program_picks_a_neighbourhood_of_the_map :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	for i in 0..<8 {
		path, _ := filepath.join({f.root, "Kicks", fmt.tprintf("zz %d.wav", i)}, context.temp_allocator)
		write_tone(t, path, 90*f64(1+i), 0.05+0.04*f64(i))
	}
	if !explore(t, &f, "bright.wav") { return }
	if !until(t, &f, "the map is measured", map_current) { return }
	settle(t, &f)
	app, rt := &f.app, f.h.runtime
	found := app.state.total
	info, _ := alicorn.node_info(rt, map_node(rt))
	size, origin := [2]f32{info.bounds.w, info.bounds.h}, [2]f32{info.bounds.x, info.bounds.y}
	place :: proc(app: ^App, p: Map_Point, size: [2]f32) -> [2]f32 {
		range, _ := map_range(app)
		return map_place(app.map_view, range, map_shape_of(p), size).at
	}
	// A square about one of them that has some of the others too, but not all.
	low, high: [2]f32
	inside, other := 0, -1
	search: for reach := f32(40); reach < 400; reach += 20 {
		for pivot in app.sound_map.points {
			at := place(app, pivot, size)
			low = {max(20, at.x-reach), max(56, at.y-reach)}
			high = {min(size.x-20, at.x+reach), min(size.y-44, at.y+reach)}
			inside, other = 0, -1
			for p, i in app.sound_map.points {
				q := place(app, p, size)
				if q.x > low.x && q.y > low.y && q.x < high.x && q.y < high.y { inside += 1 } else { other = i }
			}
			if inside > 1 && other >= 0 { break search }
		}
	}
	if !testing.expectf(t, inside > 1 && inside < found, "%d of %d lie together", inside, found) { return }
	center := app.map_view.center
	low, high = low+origin, high+origin
	path := [?][2]f32{{low.x, high.y}, low, {high.x, low.y}, high}
	testing.expect_value(t, testui.drag_through(&f.h, path[:], {shift=true}), testui.Status.Ok)
	if !until(t, &f, "they are picked", picked) { return }
	testing.expect_value(t, app.state.similar.picked, inside)
	testing.expect_value(t, app.state.total, inside)
	testing.expect_value(t, app.map_view.center, center)
	testing.expect_value(t, len(app.sound_map.points), found)
	said := testui.find(&f.h, {name=fmt.tprintf("%d of %d sounds picked", inside, found), match_name=true})
	defer testui.destroy_find_result(&said)
	testing.expect(t, said.match == .Unique && said.element.role == .Status)

	// Ctrl and a click takes one away, Shift and a click adds one.
	want :: proc(t: ^testing.T, f: ^Library_Fixture, count: int, what: string) {
		for _ in 0..<400 {
			if f.app.state.similar.picked == count { break }
			if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(5*time.Millisecond) }
		}
		testing.expect_value(t, f.app.state.similar.picked, count)
		testing.expect(t, f.app.state.similar.picked == count, what)
	}
	away := origin+place(app, app.sound_map.points[other], size)
	testing.expect_value(t, testui.drag_through(&f.h, {away}, {shift=true}), testui.Status.Ok)
	want(t, &f, inside+1, "one was added")
	settle(t, &f)
	testing.expect_value(t, testui.drag_through(&f.h, {away}, {control=true}), testui.Status.Ok)
	want(t, &f, inside, "and taken away")

	// Moving the map, or measuring otherwise, keeps them.
	map_zoom_to(&app.map_view, 2)
	map_axis_choose(app, 0, .Brightness)
	testing.expect_value(t, testui.refresh(&f.h), testui.Status.Ok)
	settle(t, &f)
	testing.expect_value(t, app.state.similar.picked, inside)

	// Dragged from over the list, all of them go.
	row, _ := alicorn.node_by_key(rt, alicorn.key_string("picked-count"), .Text)
	if box, ok := alicorn.node_info(rt, row); testing.expect(t, ok, "the count is shown") {
		at := [2]f32{box.bounds.x+4, box.bounds.y+box.bounds.h/2}
		testing.expect_value(t, testui.drag_through(&f.h, {at, at+{30, 0}}), testui.Status.Ok)
		testing.expect_value(t, len(testui.dragged_files(&f.h)), inside)
	}
	expect_click(t, &f, "Add the picked sounds to favorites")
	if !until(t, &f, "they are favorites", proc(app: ^App) -> bool { return app.state.similar.picked_favorites == app.state.similar.picked }) { return }

	// Escape lists all of them, and is still in the similar sounds.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	want(t, &f, 0, "nothing is picked")
	testing.expect(t, app.state.similar.listed && app.state.total == found)
	settle(t, &f)

	// Everything near the chosen one, and further with a larger number.
	testing.expect_value(t, testui.press_key(&f.h, .N), testui.Status.Ok)
	if !until(t, &f, "what is near is picked", picked) { return }
	settle(t, &f)
	near := app.state.similar.picked
	chosen := strings.clone(app.state.selected.path, context.temp_allocator)
	field := testui.find(&f.h, {name="Reach on the map", match_name=true})
	defer testui.destroy_find_result(&field)
	if !testing.expect(t, field.match == .Unique && alicorn.focus(rt, field.element.visual_node), "the reach is a number") { return }
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	testing.expect_value(t, testui.type_text(&f.h, "100"), testui.Status.Ok)
	testing.expect_value(t, testui.press_key(&f.h, .Return), testui.Status.Ok)
	for _ in 0..<200 { if app.state.similar.picked > near { break }; if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) } else { time.sleep(5*time.Millisecond) } }
	testing.expectf(t, app.state.similar.picked > near, "%d, then %d", near, app.state.similar.picked)
	testing.expect_value(t, app.state.selected.path, chosen)
}

@(test)
test_program_leans_the_matches_by_a_lens :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) { return }
	for i in 0..<8 {
		path, _ := filepath.join({f.root, "Kicks", fmt.tprintf("zz %d.wav", i)}, context.temp_allocator)
		write_tone(t, path, 90*f64(1+i), 0.05+0.04*f64(i))
	}
	if !explore(t, &f, "bright.wav") { return }
	if !until(t, &f, "the map is measured", map_current) { return }
	settle(t, &f)
	app := &f.app
	found := app.state.total
	chosen := strings.clone(app.state.selected.path)
	defer delete(chosen)
	first := strings.clone(app.window.entries[0].path)
	defer delete(first)

	// The list goes by it as the slider moves, and what was chosen stays chosen.
	testing.expect_value(t, testui.press_key(&f.h, .L), testui.Status.Ok)
	settle(t, &f)
	expect_click(t, &f, "Shorter to longer")
	for _ in 0..<12 { testing.expect_value(t, testui.press_key(&f.h, .Left), testui.Status.Ok) }
	if !until(t, &f, "the shortest come first", proc(app: ^App) -> bool { return app.state.similar.lens.length == -1 && map_current(app) && !app.lens.waiting }) { return }
	settle(t, &f)
	testing.expect_value(t, app.state.total, found)
	testing.expect_value(t, app.state.selected.path, chosen)
	entries := app.window.entries
	for i in 1..<len(entries) { testing.expect(t, entries[i-1].active_ms <= entries[i].active_ms) }
	testing.expect_value(t, lens_name(app.state.similar.lens), "Shorter")
	testing.expect_value(t, alicorn.scroll_region_offset(f.h.runtime, app.list_node), 0)
	testing.expect_value(t, lens_reason(app, entries[0]), "Shorter than 100% of the matches")
	unknown := entries[0]
	unknown.standing = nil
	testing.expect_value(t, lens_reason(app, unknown), "Not measured, so last")

	// Kept, put away, and used again.
	expect_click(t, &f, "Kept lenses")
	expect_click(t, &f, "Keep this lens")
	if !until(t, &f, "it is kept", proc(app: ^App) -> bool { return len(app.state.similar.lenses) == 1 }) { return }
	settle(t, &f)
	expect_click(t, &f, "No lens")
	if !until(t, &f, "nothing leans", proc(app: ^App) -> bool { return app.state.similar.lens == {} && !lens_busy(app) }) { return }
	settle(t, &f)
	testing.expect_value(t, app.window.entries[0].path, first)
	expect_click(t, &f, "Kept lenses")
	expect_click(t, &f, "Shorter")
	if !until(t, &f, "it is used again", proc(app: ^App) -> bool { return app.state.similar.lens.length == -1 }) { return }

	// Names and folders are listed as ever.
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "the library is back", browsing) { return }
	testing.expect(t, len(app.window.entries[0].standing) == 0)
	testing.expect_value(t, lens_reason(app, app.window.entries[0]), "")
}

// The map opens when it is asked for, with A in it, and looks alive for as long as the
// search takes. What comes then comes outward from A, and all of it comes to rest.
@(test)
test_program_opens_the_map_before_there_is_an_answer :: proc(t: ^testing.T) {
	f: Library_Fixture
	if !fixture_open(t, &f) { return }
	defer fixture_close(&f)
	if !until(t, &f, "the folder lists", browsing) || !explore(t, &f, "bright.wav") { return }
	settle(t, &f)
	close_similar(&f.app)
	if !until(t, &f, "the folder is back", browsing) { return }
	settle(t, &f)
	rt := f.h.runtime
	canvas :: proc(rt: ^alicorn.Runtime, key: string) -> alicorn.Node_ID {
		node, _ := alicorn.node_by_key(rt, alicorn.key_string(key), .Custom_Surface)
		return node
	}
	f.app.search_delay = 0.6
	find_similar(&f.app, f.app.state.selected.path)
	if !until(t, &f, "it opens", proc(app: ^App) -> bool { return app.state.similar.listed }) { return }
	testing.expect_value(t, f.app.state.similar.status, "searching")
	testing.expect_value(t, len(f.app.sound_map.points), 0)
	size, _ := map_size(&f.app, rt)
	pair := map_pair(&f.app, size)
	testing.expect(t, pair.a.exists && !pair.b.exists, "A is alone in it")
	_ = testui.advance_time(&f.h, 420*time.Millisecond)
	expect_shown(t, &f, "Finding similar sounds…")
	pulse := rt.gpu_surface_drawings[canvas(rt, "sound-map-pulse")]
	if !testing.expect(t, pulse != nil && len(pulse.vertices) > 0, "a ring is on its way") { return }
	described := f.h.description_epoch
	for _ in 0..<5 { _ = testui.advance_time(&f.h, 16*time.Millisecond) }
	testing.expect_value(t, f.h.description_epoch, described)

	if !until(t, &f, "results", similar_listed) { return }
	sounds := rt.gpu_surface_drawings[canvas(rt, "sound-map")]
	testing.expectf(t, sounds.motion.showing && len(f.app.sound_map.points) == 2 && f.app.state.total == 2, "the list is whole at once: %v %v %v", sounds.motion.showing, len(f.app.sound_map.points), f.app.state.total)
	first := sounds.parts[sounds.part_index[map_part_of(f.app.sound_map.points[0].path)]-1]
	testing.expect(t, first.look.opacity < 0.5, "a sound is not there at once")
	_ = testui.advance_time(&f.h, 460*time.Millisecond)
	testing.expect(t, !sounds.motion.showing && !rt.gpu_surface_drawings[canvas(rt, "sound-map-pulse")].motion.showing, "all of it is seen")
	_ = testui.advance_time(&f.h, 240*time.Millisecond)
	testing.expect(t, !alicorn.canvas_moving(rt, canvas(rt, "sound-map")) && !alicorn.canvas_moving(rt, canvas(rt, "sound-map-pulse")), "it has settled")
	settle(t, &f)
	testing.expect_value(t, alicorn.motion_activity(rt).active_owners, 0)

	// Turned back in the middle of a search, and what it finds stays away.
	close_similar(&f.app)
	if !until(t, &f, "the folder is back", browsing) { return }
	settle(t, &f)
	find_similar(&f.app, f.app.state.selected.path)
	if !until(t, &f, "it opens", proc(app: ^App) -> bool { return app.state.similar.listed }) { return }
	_ = testui.advance_time(&f.h, 60*time.Millisecond)
	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	if !until(t, &f, "it turns back before the answer", browsing) { return }
	time.sleep(700*time.Millisecond)
	if testui.wake_pending(&f.h) { _ = testui.wake(&f.h) }
	testing.expect(t, browsing(&f.app), "the library stays")
	settle(t, &f)

	// With Reduced Motion everything is there at once, and words say what is done.
	_ = alicorn.style_root_accessibility_set(rt, alicorn.Accessibility_Appearance_Preferences{reduce_motion=true})
	find_similar(&f.app, f.app.state.selected.path)
	if !until(t, &f, "it opens", proc(app: ^App) -> bool { return app.state.similar.listed }) { return }
	expect_shown(t, &f, "Finding similar sounds…")
	testing.expect(t, !alicorn.canvas_moving(rt, canvas(rt, "sound-map-pulse")) && len(rt.gpu_surface_drawings[canvas(rt, "sound-map-pulse")].vertices) == 0, "no ring")
	if !until(t, &f, "results", similar_listed) { return }
	testing.expect(t, !alicorn.canvas_moving(rt, canvas(rt, "sound-map")), "no reveal")
}
