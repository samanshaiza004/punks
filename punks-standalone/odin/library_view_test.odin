package main

import "core:fmt"
import "core:testing"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

layout_test_app :: proc() -> App {
	rows := make([]Entry, 40, allocator=context.temp_allocator)
	for &row, index in rows {
		row = Entry{
			id=fmt.tprintf("fixture-audio-%d", index), index=index,
			name=fmt.tprintf("808 - Long sample name %02d.wav", index),
			format="wav", size=128000,
		}
	}
	tabs := make([]Tab_View, 2, allocator=context.temp_allocator)
	tabs[0], tabs[1] = Tab_View{id=1, title="Drum Machines"}, Tab_View{id=2, title="Field recordings"}
	crumbs := make([]string, 2, allocator=context.temp_allocator)
	crumbs[0], crumbs[1] = "Samples", "Drum Machines"
	return App{
		state=State{
			ready=true, total=len(rows), count=len(rows), listing_revision=1,
			tabs=tabs, active_tab=1, selected_index=0, selected=rows[0],
			breadcrumbs=crumbs, can_navigate_up=true,
		},
		window=Entry_Window{v=1, listing_revision=1, total=len(rows), entries=rows},
		folders=Folder_Window{v=1, listing_revision=1},
	}
}

layout_test_bounds :: proc(t: ^testing.T, rt: ^alicorn.Runtime, key: string, kind: alicorn.Node_Kind) -> alicorn.Rect {
	id, found := alicorn.node_by_key(rt, alicorn.key_string(key), kind)
	testing.expect(t, found, fmt.tprintf("Expected retained node %s", key))
	info, valid := alicorn.node_info(rt, id)
	testing.expect(t, valid, fmt.tprintf("Expected geometry for %s", key))
	return info.bounds
}

// build describes one frame on a bare Runtime, as a host would, for the tests
// that measure retained geometry. program_test.odin runs the whole program.
build :: proc(app: ^App, rt: ^alicorn.Runtime, _width, _height: int, dpi: f32) -> alicorn.Node_ID {
	_ = alicorn.runtime_set_display_scale(rt, dpi)
	ctx, needed := alicorn.begin_frame(rt)
	if !needed { return 0 }
	describe(app, &ctx)
	alicorn.end_frame(&ctx)
	root, _ := alicorn.node_by_key(rt, alicorn.key_string("punks-workspace"), .Container)
	return root
}

layout_test_build :: proc(app: ^App, rt: ^alicorn.Runtime, width, height: int, dpi: f32) -> alicorn.Node_ID {
	// Native hosts inject a monotonic timestamp before every description. The
	// headless frontend fixture does the same with a deterministic clock.
	_ = alicorn.motion_clock_set_time(rt, alicorn.Motion_Time(i64(app.builds)*100_000_000))
	return build(app, rt, width, height, dpi)
}

canvas_node :: proc(rt: ^alicorn.Runtime, key: string) -> alicorn.Node_ID {
	node, _ := alicorn.node_by_key(rt, alicorn.key_string(key), .Custom_Surface)
	return node
}

audition_circle_test_describe :: proc(rt: ^alicorn.Runtime, app: ^App, activated: ^bool = nil) -> alicorn.Node_ID {
	ctx, needed := alicorn.begin_frame(rt)
	if !needed { return 0 }
	_ = alicorn.container_begin(&ctx, .Root,
		style=ui.layout_style(.Column, width=120, height=100, align=.Center, justify=.Center))
	scope := alicorn.style_environment_push(&ctx, alicorn.Style_Environment{theme=app.theme})
	id, clicked := audition_play_pause_button(&ctx, "Start", false, false, 0.25, 40)
	if activated != nil { activated^ = clicked }
	alicorn.style_environment_pop(&ctx, scope)
	alicorn.container_end(&ctx)
	alicorn.end_frame(&ctx)
	return id
}

@(test)
test_workspace_geometry_survives_resize :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	rt := alicorn.new_runtime({0, 0, 960, 720})
	defer alicorn.destroy_runtime(&rt)
	for size in ([4][2]int{{960, 720}, {800, 640}, {1200, 800}, {960, 720}}) {
		rt.viewport = {0, 0, f32(size[0]), f32(size[1])}
		alicorn.invalidate_root(&rt, "workspace resize regression")
		_ = layout_test_build(&app, &rt, size[0], size[1], 1)
		header := layout_test_bounds(t, &rt, "application-tabs", .Container)
		results := layout_test_bounds(t, &rt, "results-surface", .Container)
		deck := layout_test_bounds(t, &rt, "audition-deck", .Container)
		workspace := layout_test_bounds(t, &rt, "punks-workspace", .Container)
		list := layout_test_bounds(t, &rt, "audio-results", .Scroll_Region)
		workspace_inset, has_workspace_inset := alicorn.style_extension_length(&rt, app.theme, app.style_roles.workspace_inset)
		expected_header_y := f32(10)
		if has_workspace_inset { expected_header_y = workspace_inset.logical_units }
		testing.expect(t, abs(header.y-expected_header_y) <= 0.02 && abs(header.h-42) <= 0.02,
			"the header must stay at the top, without an empty expanding sibling")
		testing.expect(t, workspace.x == 0 && workspace.y == 0 &&
			workspace.w == f32(size[0]) && workspace.h == f32(size[1]),
			"the themed workbench must cover the complete viewport")
		testing.expect(t, results.h >= 180 && list.h >= 140,
			fmt.tprintf("results/list must retain usable space at %dx%d: %.2f / %.2f", size[0], size[1], results.h, list.h))
		testing.expect(t, results.y > header.y+header.h && deck.y >= results.y+results.h,
			"header, results and deck must remain in their own vertical bands")
		testing.expect(t, deck.h > 0 && deck.y+deck.h <= f32(size[1])-26,
			"the listening deck must remain above the status line")
		testing.expect(t, rt.diagnostic == "",
			fmt.tprintf("the layout must have no identity or scope diagnostics: %s", rt.diagnostic))
	}
}

layout_test_same_bounds :: proc(a, b: alicorn.Rect) -> bool {
	return abs(a.x-b.x) <= 0.02 && abs(a.y-b.y) <= 0.02 && abs(a.w-b.w) <= 0.02 && abs(a.h-b.h) <= 0.02
}

@(test)
test_audition_play_button_uses_circle_hit_and_keeps_button_semantics :: proc(t: ^testing.T) {
	app := App{}
	rt := alicorn.new_runtime({0, 0, 120, 100})
	defer alicorn.destroy_runtime(&rt)
	punks_styles_ensure(&app, &rt)
	id := audition_circle_test_describe(&rt, &app)
	info, has_info := alicorn.node_info(&rt, id)
	semantic, has_semantic := alicorn.semantic_node_lookup(&rt, alicorn.semantic_visual_id(id))
	testing.expect(t, has_info && info.bounds.w == 40 && info.bounds.h == 40,
		"the custom transport should retain a square layout allocation for focus and accessibility")
	testing.expect(t, has_semantic && semantic.role == .Button && semantic.label == "Start" &&
		semantic.has_bounds && semantic.bounds == info.bounds &&
		alicorn.semantic_actions_has(semantic.actions, .Press),
		"the circle should keep the ordinary Button name, Press action, and rectangular accessibility bounds")
	if !has_info { return }
	corners := [4][2]f32{
		{info.bounds.x+1, info.bounds.y+1},
		{info.bounds.x+info.bounds.w-1, info.bounds.y+1},
		{info.bounds.x+1, info.bounds.y+info.bounds.h-1},
		{info.bounds.x+info.bounds.w-1, info.bounds.y+info.bounds.h-1},
	}
	for point in corners {
		target := alicorn.hit_test(&rt, point.x, point.y)
		testing.expect(t, target != id, "a point in each rectangular allocation corner must fall outside the circular hit target")
		_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{
			kind=.Down, x=point.x, y=point.y, button=alicorn.POINTER_BUTTON_PRIMARY,
		})
		_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{
			kind=.Up, x=point.x, y=point.y, button=alicorn.POINTER_BUTTON_PRIMARY,
		})
		activated := false
		_ = audition_circle_test_describe(&rt, &app, &activated)
		testing.expect(t, !activated, "a corner click must not activate playback")
	}
	center := [2]f32{info.bounds.x+info.bounds.w/2, info.bounds.y+info.bounds.h/2}
	_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{
		kind=.Down, x=center.x, y=center.y, button=alicorn.POINTER_BUTTON_PRIMARY,
	})
	_ = alicorn.process_pointer(&rt, alicorn.Pointer_Event{
		kind=.Up, x=center.x, y=center.y, button=alicorn.POINTER_BUTTON_PRIMARY,
	})
	activated := false
	_ = audition_circle_test_describe(&rt, &app, &activated)
	testing.expect(t, activated, "a click inside the circle must activate playback")
	testing.expect(t, alicorn.focus(&rt, id) && alicorn.activate_focused(&rt, .Space),
		"the custom presentation should remain keyboard focusable and Space-activatable")
	activated = false
	_ = audition_circle_test_describe(&rt, &app, &activated)
	testing.expect(t, activated, "Space should dispatch through the same Button activation contract")
}

@(test)
test_audition_progress_uses_only_valid_backend_playback_values :: proc(t: ^testing.T) {
	fraction, available := audition_playback_progress(Playback{
		status="playing", position=25, duration=100,
	})
	testing.expect(t, available && abs(fraction-0.25) < 0.001,
		"playing progress should reflect the latest backend position and duration")
	fraction, available = audition_playback_progress(Playback{
		status="paused", position=125, duration=100,
	})
	testing.expect(t, available && fraction == 1,
		"paused progress should remain visible and clamp to the end of the track")
	_, available = audition_playback_progress(Playback{
		status="idle", position=25, duration=100,
	})
	testing.expect(t, !available, "idle playback should not show a stale progress arc")
	_, available = audition_playback_progress(Playback{
		status="playing", position=25, duration=0,
	})
	testing.expect(t, !available, "a missing or invalid duration must not produce an arc")
}

// The compact case composes the same deck beneath a growing results surface
// without the desktop sidebar. It validates the component at dock widths.
audition_stability_describe :: proc(app: ^App, rt: ^alicorn.Runtime, width, height: int, compact_fixture: bool) {
	if !compact_fixture { _ = build(app, rt, width, height, 1); return }
	app.viewport_width = width
	ctx, needed := alicorn.begin_frame(rt)
	if !needed { return }
	punks_styles_ensure(app, rt)
	_ = alicorn.container_begin(&ctx, .Root, style=ui.layout_style(.Column, grow=1))
	scope := alicorn.style_environment_push(&ctx, alicorn.Style_Environment{theme=app.theme})
	if ui.panel(&ctx, key="results-surface", height=-1, grow=1) {
		_ = ui.text(&ctx, "Results")
	}
	render_audio_deck(app, &ctx)
	alicorn.style_environment_pop(&ctx, scope)
	alicorn.container_end(&ctx)
	alicorn.end_frame(&ctx)
}

@(test)
test_audition_slots_stay_stable_across_loading_seeking_and_errors :: proc(t: ^testing.T) {
	testing.expect(t, format_audio_time(59.999) == "1:00.00", "time rounding should carry into the next minute")
	scenarios := [?]struct {width, height: int, scale: f32, compact_fixture: bool}{
		{1600, 1000, 1, false}, {960, 720, 1, false}, {620, 720, 1.4, false},
		{350, 600, 1, true}, {350, 600, 1.4, true},
	}
	regions := [?]struct {key: string, kind: alicorn.Node_Kind}{
		{"results-surface", .Container}, {"audition-deck", .Container},
		{"audition-deck-highlight", .Container},
		{"audition-track-info", .Container}, {"waveform-timeline", .Grid},
		{"audition-status-indicator", .Container},
		{"waveform-footer", .Grid}, {"audition-transport", .Container},
		{"audition-volume-row", .Container}, {"audition-start-pause", .Button},
		{"waveform-current-time", .Text}, {"waveform-status", .Text},
	}
	long_file := "Samples/A very long audio recording filename with many descriptive words that must remain on one line even while preparing another source recording for audition.wav"
	other_file := "Samples/Another very long source filename being decoded while the previous recording's waveform is still available.mp3"
	error_message := "A long decoder error containing detailed source context and multiple explanatory sentences must stay in its reserved status slot without changing the height of the deck or the results above it."
	for scenario in scenarios {
		app := layout_test_app()
		app.search, _ = ui.text_buffer("", context.allocator)
		defer ui.text_buffer_destroy(&app.search)
		rt := alicorn.new_runtime({0, 0, f32(scenario.width), f32(scenario.height)})
		defer alicorn.destroy_runtime(&rt)
		_ = alicorn.motion_clock_set_time(&rt, 0)
		_ = alicorn.style_root_accessibility_observation_set(&rt,
			alicorn.Accessibility_Appearance_Observation{text_scale=scenario.scale, text_scale_known=true})
		peaks := make([][2]i16, 512, allocator=context.temp_allocator)
		for &peak in peaks { peak = {-8000, 16000} }
		original: [len(regions)]alicorn.Rect
		identities: [len(regions)]alicorn.Node_ID
		seek_identity: alicorn.Node_ID
		for phase in 0..<9 {
			app.state.audio_error = ""
			app.waveform_view.pending = false
			app.state.playback = Playback{status="idle"}
			app.waveform = {}
			if phase >= 2 && phase <= 6 {
				app.waveform = Waveform_Window{file=long_file, duration=100_000_000, peaks=peaks}
				app.state.waveform_file = long_file
				app.state.waveform = Resource{id=1, generation=1}
				app.state.selected.name = path_basename(long_file)
				app.state.selected.path = long_file
				app.state.selected.size = 999_999_999_999
				app.state.playback = Playback{status="playing", file=long_file, duration=100_000_000, position=99_999_999.99}
			}
			if phase == 1 { app.state.playback = Playback{status="loading", file=long_file} }
			if phase == 3 { app.state.playback.status = "paused" }
			if phase == 4 { app.waveform_view.pending = true; app.waveform_view.fraction = 0.87; app.state.playback.status = "loading" }
			if phase == 6 { app.state.playback = Playback{status="loading", file=other_file} }
			if phase == 7 { app.state.audio_error = error_message }
			alicorn.invalidate_root(&rt, "audition state transition")
			audition_stability_describe(&app, &rt, scenario.width, scenario.height, scenario.compact_fixture)
			for region, index in regions {
				bounds := layout_test_bounds(t, &rt, region.key, region.kind)
				id, _ := alicorn.node_by_key(&rt, alicorn.key_string(region.key), region.kind)
				if phase == 0 { original[index] = bounds; identities[index] = id }
				else {
					testing.expect(t, layout_test_same_bounds(bounds, original[index]) && id == identities[index],
						fmt.tprintf("%s changed geometry/identity in state %d at %dx%d scale %.1f: %v -> %v", region.key, phase,
							scenario.width, scenario.height, scenario.scale, original[index], bounds))
				}
			}
			deck := layout_test_bounds(t, &rt, "audition-deck", .Container)
			deck_highlight := layout_test_bounds(t, &rt, "audition-deck-highlight", .Container)
			deck_inset, has_deck_inset := alicorn.style_extension_length(&rt, app.theme, app.style_roles.deck_inset)
			expected_deck_inset := f32(12)
			if has_deck_inset { expected_deck_inset = deck_inset.logical_units }
			testing.expect(t, layout_test_same_bounds(deck_highlight,
				alicorn.Rect{deck.x+expected_deck_inset, deck.y+1, deck.w-2*expected_deck_inset, 2}),
				"the positioned deck highlight should stay inside top padding without changing the deck layout")
			footer, _ := alicorn.node_by_key(&rt, alicorn.key_string("waveform-footer"), .Grid)
			for child, index in rt.nodes[footer].children {
				node := rt.nodes[child]
				testing.expect(t, node.text_style.overflow == .Ellipsis && len(node.text_run.lines) <= 1 &&
					node.text_run.height <= node.bounds.h+0.02, "footer text must remain on one line inside its assigned band")
				if index > 0 {
					previous := rt.nodes[rt.nodes[footer].children[index-1]].bounds
					testing.expect(t, previous.x+previous.w <= node.bounds.x+0.02,
						"numeric time and status slots must not overlap")
				}
			}
			for band_key in ([?]string{"audition-track-info", "audition-transport", "audition-volume-row"}) {
				band, _ := alicorn.node_by_key(&rt, alicorn.key_string(band_key), .Container)
				bounds := rt.nodes[band].bounds
				for child in rt.nodes[band].children {
					node := rt.nodes[child]
					testing.expect(t, node.bounds.x >= bounds.x-0.02 && node.bounds.x+node.bounds.w <= bounds.x+bounds.w+0.02 &&
						node.bounds.y >= bounds.y-0.02 && node.bounds.y+node.bounds.h <= bounds.y+bounds.h+0.02,
						fmt.tprintf("%s must contain every control at %d width, scale %.1f, phase %d", band_key, scenario.width, scenario.scale, phase))
					if node.kind == .Text {
						testing.expect(t, node.text_style.overflow == .Ellipsis && len(node.text_run.lines) <= 1 &&
							node.text_run.height <= node.bounds.h+0.02, "track metadata and volume labels must remain bounded to one line")
					}
				}
			}
			seek, _ := alicorn.node_by_key(&rt, alicorn.key_string("audition-seek"), .Slider)
			if phase == 0 { seek_identity = seek }
			testing.expect(t, seek == seek_identity, "waveform interaction identity should survive every source state")
			if phase == 2 { testing.expect(t, alicorn.focus(&rt, seek), "a ready waveform must accept keyboard focus") }
			if phase >= 3 && phase <= 5 {
				testing.expect(t, alicorn.focused_node(&rt) == seek, "pause/seek state updates must preserve waveform focus")
			}
			if phase == 4 {
				status, _ := alicorn.node_by_key(&rt, alicorn.key_string("waveform-status"), .Text)
				testing.expect(t, rt.nodes[status].text == "Seeking" &&
					len(rt.nodes[canvas_node(&rt, "waveform-peaks")].surface_segments) > 2,
					"a pending decode within the same source should keep its waveform and reserved Seeking status")
			}
			if phase == 6 {
				name, _ := alicorn.node_by_key(&rt, alicorn.key_string("audition-track-name"), .Text)
				testing.expect(t, rt.nodes[name].text == path_basename(other_file) && !waveform_ready(&app) &&
					len(rt.nodes[canvas_node(&rt, "waveform-peaks")].surface_segments) == 1 &&
					len(rt.nodes[canvas_node(&rt, "waveform-playhead")].surface_segments) == 0,
					"loading a different source must show its placeholder rather than the old recording's peaks or playhead")
			}
			testing.expect(t, rt.diagnostic == "",
				fmt.tprintf("stable audition slots must not produce runtime diagnostics: %s", rt.diagnostic))
		}
	}
}

@(test)
test_audition_controls_fit_narrow_large_text_and_retain_focus :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	app.state.waveform_file = app.state.selected.path
	app.waveform.file = app.state.selected.path
	app.waveform.duration = 1.25
	app.waveform.peaks = make([][2]i16, 512, allocator=context.temp_allocator)
	app.state.playback = Playback{
		status="playing", file=app.state.selected.path, position=0.4, duration=2,
	}
	app.state.volume = 0.7
	rt := alicorn.new_runtime({0, 0, 620, 720})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.style_root_accessibility_observation_set(
		&rt,
		alicorn.Accessibility_Appearance_Observation{text_scale=1.4, text_scale_known=true},
	)
	_ = layout_test_build(&app, &rt, 620, 720, 1)

	deck := layout_test_bounds(t, &rt, "audition-deck", .Container)
	previous := layout_test_bounds(t, &rt, "audition-previous", .Button)
	start_pause := layout_test_bounds(t, &rt, "audition-start-pause", .Button)
	stop := layout_test_bounds(t, &rt, "audition-stop", .Button)
	next := layout_test_bounds(t, &rt, "audition-next", .Button)
	start_id, start_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-start-pause"), .Button)
	stop_id, stop_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-stop"), .Button)
	seek_id, has_seek := alicorn.node_by_key(&rt, alicorn.key_string("audition-seek"), .Slider)
	volume_id, has_volume := alicorn.node_by_key(&rt, alicorn.key_string("audition-volume"), .Slider)
	button_ordered := previous.x+previous.w <= start_pause.x &&
		start_pause.x+start_pause.w <= stop.x && stop.x+stop.w <= next.x
	controls_inside := previous.x >= deck.x && next.x+next.w <= deck.x+deck.w &&
		previous.y >= deck.y && next.y+next.h <= deck.y+deck.h
	testing.expect(t, start_found && rt.nodes[start_id].label == "Pause",
		"playing state should expose the Pause action")
	testing.expect(t, stop_found && rt.nodes[stop_id].label == "Stop",
		"Stop should remain a separate action")
	testing.expect(t, has_seek && has_volume,
		"loaded playback should expose waveform seek semantics and the volume slider")
	testing.expect(t, button_ordered && controls_inside,
		"transport buttons should remain ordered and inside the audition deck at narrow width and 140% text scale")
	if !has_seek || !has_volume { return }

	testing.expect(t, alicorn.focus(&rt, volume_id), "the volume slider should accept keyboard focus")
	app.state.playback.status = "paused"
	app.state.volume = 0.55
	alicorn.invalidate_root(&rt, "paused playback and volume state adopted")
	_ = layout_test_build(&app, &rt, 620, 720, 1)
	updated_start_id, updated_start_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-start-pause"), .Button)
	updated_volume_id, updated_volume_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-volume"), .Slider)
	testing.expect(t, updated_start_found && rt.nodes[updated_start_id].label == "Start",
		"paused playback should offer Start to resume")
	testing.expect(t, updated_volume_found && updated_volume_id == volume_id &&
		alicorn.focused_node(&rt) == volume_id,
		"updating playback state should retain volume-slider identity and focus")

	testing.expect(t, alicorn.focus(&rt, seek_id), "the waveform should accept keyboard focus")
	app.state.playback.position = 0.8
	alicorn.invalidate_root(&rt, "playhead position updated")
	_ = layout_test_build(&app, &rt, 620, 720, 1)
	updated_seek_id, updated_seek_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-seek"), .Slider)
	testing.expect(t, updated_seek_found && updated_seek_id == seek_id &&
		alicorn.focused_node(&rt) == seek_id,
		"playhead updates should retain waveform identity and focus")
	testing.expect(t, rt.diagnostic == "",
		fmt.tprintf("narrow high-text transport layout should have no runtime diagnostic: %s", rt.diagnostic))
}

@(test)
test_result_buttons_render_one_filename_and_keep_accessible_names :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	rt := alicorn.new_runtime({0, 0, 960, 720})
	defer alicorn.destroy_runtime(&rt)
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	filename := app.window.entries[0].name
	text_count, button_label_count := 0, 0
	for id in rt.order {
		node := rt.nodes[id]
		if node.kind == .Text && node.text == filename { text_count += 1 }
		if node.kind == .Button && node.label == filename { button_label_count += 1 }
	}
	testing.expect(t, text_count == 2 && button_label_count == 0,
		"the first filename appears once in its result row and once in the deck; the row button must not paint a duplicate label")
	row, found := alicorn.node_by_key(&rt, alicorn.key_string(app.window.entries[0].id), .Button)
	testing.expect(t, found, "the audio result button must be retained")
	semantic, exported := alicorn.semantic_node_lookup(&rt, punks_row_semantic_id(app.window.entries[0].id))
	testing.expect(t, exported && semantic.label == filename &&
		alicorn.semantic_actions_has(semantic.actions, .Press),
		"custom row content must preserve its accessible name and Press action")
}

@(test)
test_waveform_retains_signed_geometry_and_updates_only_the_playhead :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	app.waveform = Waveform_Window{duration=89.3, peaks=make([][2]i16, 512, allocator=context.temp_allocator)}
	for &peak in app.waveform.peaks { peak = {8192, 24576} }
	app.state.playback = Playback{status="playing", position=12, duration=89.3}
	rt := alicorn.new_runtime({0, 0, 1200, 800})
	defer alicorn.destroy_runtime(&rt)
	_ = layout_test_build(&app, &rt, 1200, 800, 1.5)
	peaks_node, head_node, seek_node := canvas_node(&rt, "waveform-peaks"), canvas_node(&rt, "waveform-playhead"), waveform_seek_node(&rt)
	peak_info, peak_ok := alicorn.node_info(&rt, peaks_node)
	head_info, head_ok := alicorn.node_info(&rt, head_node)
	seek_info, seek_ok := alicorn.node_info(&rt, seek_node)
	testing.expect(t, peak_ok && head_ok && seek_ok && peak_info.bounds == head_info.bounds &&
		peak_info.bounds == seek_info.bounds, "the painted waveform, playhead and seek hit region must coincide")
	if !peak_ok || !head_ok { return }
	segments := rt.nodes[peaks_node].surface_segments
	testing.expect(t, len(segments) > 64 && len(segments) <= 514,
		"detail should adapt to width, using the bounded 512-peak envelope instead of 64 widgets")
	testing.expect(t, segments[2].start.y < peak_info.bounds.h/2 && segments[2].end.y < peak_info.bounds.h/2,
		"a positive-only source must stay above the center, preserving its signed envelope")
	peaks, _ := alicorn.gpu_surface_context(&rt, peaks_node)
	head, _ := alicorn.gpu_surface_context(&rt, head_node)
	app.state.playback.position = 42
	_ = layout_test_build(&app, &rt, 1200, 800, 1.5)
	updated_peaks, _ := alicorn.gpu_surface_context(&rt, peaks_node)
	updated_head, _ := alicorn.gpu_surface_context(&rt, head_node)
	testing.expect(t, peaks.payload_revision == updated_peaks.payload_revision &&
		head.payload_revision < updated_head.payload_revision,
		fmt.tprintf("a moving playhead must leave the peaks alone: peaks %d/%d, head %d/%d",
		peaks.payload_revision, updated_peaks.payload_revision, head.payload_revision, updated_head.payload_revision))
	semantic, ok := alicorn.semantic_node_lookup(&rt, alicorn.semantic_visual_id(seek_node))
	testing.expect(t, ok && semantic.role == .Slider && semantic.has_numeric_value &&
		alicorn.semantic_actions_has(semantic.actions, .Set_Value), "waveform seeking must expose a real accessible range control")
}

@(test)
test_waveform_drag_uses_source_axis_coalesces_and_commits_final_target :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	app.waveform = Waveform_Window{start=20, duration=5, peaks=make([][2]i16, 512, allocator=context.temp_allocator)}
	app.state.playback = Playback{status="paused", position=21, duration=120}
	rt := alicorn.new_runtime({0, 0, 960, 720})
	defer alicorn.destroy_runtime(&rt)
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	bounds := layout_test_bounds(t, &rt, "audition-seek", .Slider)
	event := alicorn.Pointer_Event{kind=.Down, x=bounds.x+8+(bounds.w-16)*0.25,
		y=bounds.y+bounds.h/2, button=alicorn.POINTER_BUTTON_PRIMARY}
	target := alicorn.process_pointer(&rt, event)
	testing.expect(t, target == waveform_seek_node(&rt), "inert graphics must pass clicks to their seek interaction owner")
	waveform_pointer(&app, &rt, event, target)
	testing.expect(t, app.waveform_view.pending && abs(app.waveform_view.fraction-0.25) < 0.001 &&
		abs(app.waveform.start+f64(app.waveform_view.fraction)*app.waveform.duration-21.25) < 0.001,
		"seeking must use the visible source interval, including a nonzero window origin")
	for index in 0..<100 {
		event.kind = .Move
		event.x = bounds.x+f32(index)*bounds.w/100
		target = alicorn.process_pointer(&rt, event)
		waveform_pointer(&app, &rt, event, target)
	}
	before_release := app.next_diagnostic_request_id
	event.kind = .Up
	event.x = bounds.x+bounds.w+200
	target = alicorn.process_pointer(&rt, event)
	waveform_pointer(&app, &rt, event, target)
	testing.expect(t, app.next_diagnostic_request_id == before_release+1 && before_release < 100 &&
		app.waveform_view.fraction == 1 && !app.waveform_view.dragging,
		"scrubbing must coalesce moves, retain capture outside the waveform, and always submit the clamped release target")
	testing.expect(t, app.state.playback.status == "paused", "a seek must not optimistically change transport state")
	testing.expect(t, alicorn.focus(&rt, waveform_seek_node(&rt)), "waveform should be keyboard focusable")
	_ = alicorn.set_focused_slider_bound(&rt, .Minimum)
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	testing.expect(t, app.waveform_view.fraction == 0, "Home should seek to the beginning of the displayed source interval")
}

@(test)
test_audition_status_motion_is_presentation_only_and_returns_idle :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	rt := alicorn.new_runtime({0, 0, 960, 720})
	defer alicorn.destroy_runtime(&rt)
	_ = alicorn.motion_clock_set_time(&rt, 0)
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	indicator, found := alicorn.node_by_key(&rt, alicorn.key_string("audition-status-indicator"), .Container)
	testing.expect(t, found, "the audition status indicator should reserve its slot while idle")
	if !found { return }
	initial_bounds, _ := alicorn.node_info(&rt, indicator)
	handle, owner_status := alicorn.motion_owner_begin(&rt, indicator)
	testing.expect(t, owner_status == .Ok, "the decorative status indicator should have a retained motion owner")
	initial := alicorn.motion_presentation(&rt, handle)
	testing.expect(t, initial.status == .Ok && initial.has_opacity && !initial.active,
		"the idle indicator should begin at its stable target")

	app.state.playback.status = "playing"
	alicorn.invalidate_root(&rt, "playback status changed")
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	updated_id, updated_found := alicorn.node_by_key(&rt, alicorn.key_string("audition-status-indicator"), .Container)
	updated_bounds, _ := alicorn.node_info(&rt, updated_id)
	playing := alicorn.motion_presentation(&rt, handle)
	testing.expect(t, updated_found && updated_id == indicator && updated_bounds.bounds == initial_bounds.bounds,
		"changing playback status must preserve the reserved indicator slot and retained identity")
	testing.expect(t, playing.status == .Ok && playing.active && playing.target_opacity == 1,
		"playing status should retarget the indicator's opacity without changing its layout")
	builds := app.builds
	progress := alicorn.motion_tick(&rt, alicorn.Motion_Time(250_000_000))
	intermediate := alicorn.motion_presentation(&rt, handle)
	testing.expect(t, progress.status == .Ok && intermediate.presented_opacity > initial.presented_opacity,
		"native presentation ticks should advance the indicator independently of application description")
	testing.expect(t, app.builds == builds, "motion sampling must not rebuild the Punks application")

	settled := alicorn.motion_tick(&rt, alicorn.Motion_Time(2_000_000_000))
	activity := alicorn.motion_activity(&rt)
	testing.expect(t, settled.status == .Ok && activity.active_owners == 0 && activity.active_properties == 0,
		"the indicator should retire its active response after settling")
	for index in 1..=5 {
		idle := alicorn.motion_tick(&rt, alicorn.Motion_Time(2_000_000_000+i64(index)*100_000_000))
		testing.expect(t, idle.status == .Ok && idle.changed_owners == 0 &&
			alicorn.motion_activity(&rt).active_owners == 0,
			"subsequent presentation opportunities should remain motion-idle")
	}
	testing.expect(t, app.builds == builds, "settled status motion should leave application work at zero")
}

@(test)
test_audition_status_motion_snaps_for_reduced_motion :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	rt := alicorn.new_runtime({0, 0, 960, 720})
	defer alicorn.destroy_runtime(&rt)
	preferences := alicorn.Accessibility_Appearance_Preferences{reduce_motion=true}
	testing.expect(t, alicorn.style_root_accessibility_set(&rt, preferences),
		"the native-host reduced-motion preference should be accepted by the headless fixture")
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	indicator, found := alicorn.node_by_key(&rt, alicorn.key_string("audition-status-indicator"), .Container)
	testing.expect(t, found, "the reduced-motion fixture should retain the fixed-space status indicator")
	if !found { return }
	handle, owner_status := alicorn.motion_owner_begin(&rt, indicator)
	testing.expect(t, owner_status == .Ok, "the reduced-motion indicator should have a retained owner")
	app.state.playback.status = "playing"
	alicorn.invalidate_root(&rt, "playback status changed under reduced motion")
	_ = layout_test_build(&app, &rt, 960, 720, 1)
	presentation := alicorn.motion_presentation(&rt, handle)
	activity := alicorn.motion_activity(&rt)
	testing.expect(t, presentation.status == .Ok && !presentation.active &&
		presentation.presented_opacity == 1 && presentation.target_opacity == 1 &&
		activity.active_owners == 0 && activity.active_properties == 0,
		"reduced motion should snap the decorative status indicator to its new target without scheduling animation")
}

@(test)
test_column_headings_line_up_with_rows_beside_a_scrollbar :: proc(t: ^testing.T) {
	app := layout_test_app()
	app.search, _ = ui.text_buffer("", context.allocator)
	defer ui.text_buffer_destroy(&app.search)
	rt := alicorn.new_runtime({0, 0, 1100, 760})
	defer alicorn.destroy_runtime(&rt)
	_ = layout_test_build(&app, &rt, 1100, 760, 1)
	testing.expect(t, results_scrollbar_update(&app, &rt), "40 rows scroll")
	alicorn.invalidate_root(&rt, "results scrollbar changed")
	_ = layout_test_build(&app, &rt, 1100, 760, 1)
	row, found := alicorn.node_by_key(&rt, alicorn.key_string(app.window.entries[0].id), .Button)
	testing.expect(t, found, "the first row")
	for column in ([?]string{"format", "size"}) {
		heading := layout_test_bounds(t, &rt, fmt.tprintf("results-heading-%s", column), .Text)
		cell_x := f32(-1)
		for child in rt.nodes[row].children {
			value := app.window.entries[0].format if column == "format" else format_bytes(app.window.entries[0].size)
			if rt.nodes[child].text == value { cell_x = rt.nodes[child].bounds.x }
		}
		testing.expect(t, abs(heading.x-cell_x) <= 1.5,
			fmt.tprintf("%s heading at %.1f, cells at %.1f", column, heading.x, cell_x))
	}
}

@(test)
test_audition_view_gives_each_state_one_message :: proc(t: ^testing.T) {
	off :: "Audio output is disabled for this session"
	cases := [?]struct {name: string, facts: Audition_Facts, view: Audition_View} {
		{"nothing", {playback="idle"}, {deck=.Nothing_Selected}},
		{"no device", {audio_error=off, playback="idle"}, {deck=.Nothing_Selected, notice=off}},
		{"refused play", {audio_error=off, backend_error=off, has_file=true}, {deck=.Ready, notice=off}},
		{"bad file", {backend_error="decode error: x", error_file="a.wav", has_file=true}, {deck=.Load_Failed, failure="decode error: x"}},
		{"bad file beats loading", {backend_error="decode error: x", error_file="a.wav", playback="loading"}, {deck=.Load_Failed, failure="decode error: x"}},
		{"backend", {backend_error="scan failed", has_file=true, playback="playing"}, {deck=.Playing, message="scan failed"}},
		{"app over backend", {app_error="dialog", backend_error="scan failed"}, {deck=.Nothing_Selected, message="dialog"}},
		{"seeking over loading", {playback="loading", seeking=true}, {deck=.Seeking}},
		{"paused", {playback="paused", has_file=true}, {deck=.Paused}},
	}
	for c in cases {
		view := audition_view(c.facts)
		testing.expect(t, view == c.view, fmt.tprintf("%s: %v", c.name, view))
	}
}
