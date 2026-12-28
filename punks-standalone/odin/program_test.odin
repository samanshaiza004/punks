package main

import "core:encoding/endian"
import "core:math"
import "core:os"
import "core:path/filepath"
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

	testing.expect_value(t, testui.press_key(&f.h, .Escape), testui.Status.Ok)
	until(t, &f, "the folder returns", browsing)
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

thumbnailed :: proc(app: ^App) -> bool {
	for entry in app.window.entries {
		if !entry.directory && len(entry.thumbnail) != 2*THUMBNAIL_BUCKETS { return false }
	}
	return browsing(app)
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
	testing.expect_value(t, len(f.app.thumbnails.slots), 2)
	for slot in f.app.thumbnails.slots {
		surface, ok := alicorn.gpu_surface_context(f.h.runtime, slot.node)
		testing.expect(t, ok && surface.payload_revision != 0, "the row drew its thumbnail")
	}
	expect_shown(t, &f, "5.00 s")
	// Describing again redraws nothing.
	updates := f.app.thumbnails.updates
	expect_click(t, &f, "bright.wav")
	until(t, &f, "a row selects", proc(app: ^App) -> bool { return app.state.selected.name == "bright.wav" })
	testing.expect_value(t, f.app.thumbnails.updates, updates)
}
