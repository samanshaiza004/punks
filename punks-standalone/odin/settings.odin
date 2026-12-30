package main

import "core:fmt"
import "core:strings"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

// What the person chose. The backend keeps it; the drawer shows only settings
// that do something. A change shows at once and is what the backend says again
// as soon as it has answered.
Settings :: struct {
	restore_session: bool,
	density: string,
	reduce_motion: bool,
	preview_on_click, preview_on_keys: bool,
	loop_preview: bool,
	show_waveforms, show_size: bool,
	always_on_top: bool,
}

DEFAULT_SETTINGS :: Settings{
	restore_session=true, density="comfortable", preview_on_click=true, preview_on_keys=true, show_waveforms=true,
}

// settings_width is about a third of an ordinary window, all of a narrow one, and
// never so wide that a name and its value drift apart.
settings_width :: proc(available, scale: f32) -> f32 {
	return f32(int(min(available, clamp(available*0.30, 380, 520)*min(scale, 1.3))))
}

// Secondary words here are read, not glanced at, so they are lighter than elsewhere.
SETTINGS_QUIET :: u32(0xBDBFC0)

settings_padding :: proc(width: f32) -> f32 { return clamp(width*0.055, 16, 28) }

settings_now :: proc(app: ^App) -> Settings {
	if app.settings_request > app.state.last_request_id { return app.settings_sent }
	if len(app.state.settings.density) == 0 { return DEFAULT_SETTINGS }
	return app.state.settings
}

settings_send :: proc(app: ^App, wanted: Settings) {
	s := wanted
	// The published words live only as long as their state.
	switch s.density {
	case "compact": s.density = "compact"
	case "spacious": s.density = "spacious"
	case: s.density = "comfortable"
	}
	app.next_diagnostic_request_id += 1
	app.settings_sent, app.settings_request = s, app.next_diagnostic_request_id
	send(app, Command{op="settings", settings=s, request_id=app.settings_request})
}

row_height :: proc(app: ^App) -> f32 {
	switch settings_now(app).density {
	case "compact": return 28
	case "spacious": return 44
	}
	return ROW_HEIGHT
}

// settings_motion adds the person's wish for less motion to the system's. The
// system's own is kept, to go back to.
settings_motion :: proc(app: ^App, rt: ^alicorn.Runtime) {
	wanted := settings_now(app).reduce_motion
	observation := alicorn.style_root_accessibility_observation_get(rt)
	if wanted && !observation.preferences.reduce_motion {
		observation.preferences.reduce_motion = true
		app.motion_reduced = alicorn.style_root_accessibility_observation_set(rt, observation)
	} else if !wanted && app.motion_reduced {
		observation.preferences.reduce_motion = false
		_ = alicorn.style_root_accessibility_observation_set(rt, observation)
		app.motion_reduced = false
	}
}

// pin_after_frame has the window follow the setting. What the controls show is
// what the window did, not what was asked of it.
pin_after_frame :: proc(app: ^App, window: ui.Application_Context) {
	wanted := settings_now(app).always_on_top
	if wanted == app.pinned || app.pin_refused { return }
	if ui.set_primary_window_always_on_top(window, wanted) {
		app.pinned = wanted
	} else {
		app.pin_refused = true
	}
	ui.invalidate(window, "the window was put above others, or could not be")
}

pin_toggle :: proc(app: ^App) {
	s := settings_now(app)
	s.always_on_top = !app.pinned
	app.pin_refused = false
	settings_send(app, s)
}

PIN_REFUSED :: "This system can't keep Punks on top"

render_pin :: proc(app: ^App, ctx: ^ui.UI) {
	tip := "Unpin (Ctrl+Shift+P)" if app.pinned else "Keep on top (Ctrl+Shift+P)"
	unavailable := app.pin_refused && !app.pinned
	if unavailable { tip = PIN_REFUSED }
	if key_button(app, ctx, "Always on top", "window-pin", 32, 30, {glyph=.Pinned if app.pinned else .Pin,
		quiet=true, bare=true, toggle=true, held=app.pinned, disabled=unavailable, tip=tip}) {
		pin_toggle(app)
	}
}

// settings_report asks for what the index left out, with the files or without.
settings_report :: proc(app: ^App, files: bool) {
	app.settings_unreadable = files
	send(app, Command{op="index_report", after=files})
}

settings_toggle :: proc(app: ^App, rt: ^alicorn.Runtime, from_keyboard := false) {
	app.settings_open = !app.settings_open
	if app.settings_open || app.settings_unreadable { settings_report(app, false) }
	if app.settings_open {
		app.settings_focus = from_keyboard
		return
	}
	// The drawer takes the keyboard with it, so give that back first.
	focused := alicorn.focused_node(rt)
	drawer, found := alicorn.node_by_key(rt, alicorn.key_string("settings-drawer"), .Container)
	if found && alicorn.node_is_within(rt, focused, drawer) {
		if gear, there := alicorn.node_by_key(rt, alicorn.key_string("settings-gear"), .Button); there { _ = alicorn.focus(rt, gear) }
	}
}

settings_after_frame :: proc(app: ^App, rt: ^alicorn.Runtime) {
	settings_motion(app, rt)
	if !app.settings_focus { return }
	app.settings_focus = false
	if first, found := alicorn.node_by_key(rt, alicorn.key_string(SETTINGS_FIRST), .Checkbox); found { _ = alicorn.focus(rt, first) }
}

// settings_pointer closes the drawer when the dimmed part is pressed.
settings_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	if !app.settings_open || event.kind != .Down { return }
	if app.settings_scrim == 0 || target != app.settings_scrim || event.x >= app.settings_left { return }
	settings_toggle(app, ui.runtime_of(window))
	ui.invalidate(window, "the settings were left")
}

render_settings_gear :: proc(app: ^App, ctx: ^ui.UI) {
	// It also closes what it opened, so the drawer needs no key for that.
	name := "Close settings" if app.settings_open else "Settings"
	if key_button(app, ctx, name, "settings-gear", 32, 30, {glyph=.Gear, quiet=true, bare=true, held=app.settings_open,
		tip=fmt.tprintf("%s (Ctrl+,)", name)}) {
		settings_toggle(app, ctx.runtime)
	}
}

// render_settings slides over the workspace and leaves the tabs and the deck as
// they are, so that a sound can go on while something is changed.
render_settings :: proc(app: ^App, ctx: ^ui.UI) {
	if !app.settings_open { return }
	rt := ctx.runtime
	scale := text_scale(rt)
	bounds := ui.viewport_bounds(ctx)
	top := title_height(rt)+2
	height := max(80, bounds.h-top-1-audition_layout(app, ctx).height-1-status_height(app, rt))
	width := settings_width(bounds.w, scale)
	padding := settings_padding(width)
	app.settings_left = bounds.w-width

	dim := ui.box(ctx, key="settings-dim", width=bounds.w, height=height, fill=ui.Color{0, 0, 0, 0.28})
	_ = ui.motion_presence(ctx, dim)
	_ = alicorn.position_child(ctx, dim, alicorn.positioned(0, top))
	// It takes every press between the tabs and the deck that no control of the
	// drawer takes.
	scrim := alicorn.gpu_geometry_surface(ctx, "settings-scrim", ui.layout_style(width=bounds.w, height=height), surface_interaction=.Pointer)
	app.settings_scrim = scrim
	_ = alicorn.position_child(ctx, scrim, alicorn.positioned(0, top))

	drawer: alicorn.Node_ID
	if ui.panel(ctx, key="settings-drawer", width=width, height=height, clip=true, fill=ui.rgb(BODY), label="Settings") {
		drawer = ui.current_container(ctx)
		_ = ui.motion_presence(ctx, drawer, {width, 0})
		if ui.row(ctx, key="settings-heading", height=48*scale, gap=8, align=.Center, clip=true) {
			_ = ui.text(ctx, "", key="settings-heading-inset", style=ui.layout_style(width=padding-8))
			if app.settings_unreadable {
				if key_button(app, ctx, "Back to settings", "settings-back", 32, 32, {glyph=.Back, quiet=true, tip="Back to settings"}) { settings_report(app, false) }
			}
			_ = ui.text(ctx, "Files that could not be read" if app.settings_unreadable else "Settings", key="settings-title", size=SIZE_NAME, style=ui.layout_style(grow=1),
				text_style=alicorn.Text_Style{font_weight=700, overflow=.Ellipsis})
			_ = ui.text(ctx, "", key="settings-heading-end", style=ui.layout_style(width=0))
		}
		rule(ctx, "settings-heading-rule")
		if app.settings_unreadable {
			if ui.scroll_column(ctx, "Files that could not be read", key="settings-files-scroll") {
				if ui.column(ctx, key="settings-files", padding=padding, gap=2) { settings_files(app, ctx, scale) }
			}
		} else if ui.scroll_column(ctx, "Settings list", key="settings-scroll") {
			if ui.column(ctx, key="settings-body", padding=padding, gap=4) { settings_groups(app, ctx, width-2*padding-alicorn.SCROLLBAR_THICKNESS, scale) }
		}
	}
	_ = alicorn.position_child(ctx, drawer, alicorn.positioned(app.settings_left, top))
}

SETTINGS_FIRST :: "Open the last tabs at startup"

@(private="file")
settings_groups :: proc(app: ^App, ctx: ^ui.UI, width, scale: f32) {
	s := settings_now(app)
	changed := false

	settings_title(ctx, "GENERAL", "settings-general", scale, first=true)
	changed |= settings_check(ctx, SETTINGS_FIRST, &s.restore_session)
	pinned := app.pinned
	unavailable := app.pin_refused && !app.pinned
	if settings_check(ctx, "Always on top", &pinned, disabled=unavailable) { pin_toggle(app) }
	if unavailable { settings_note(ctx, PIN_REFUSED, "settings-pin-refused") }
	changed |= settings_check(ctx, "Reduce motion", &s.reduce_motion)

	settings_title(ctx, "AUDITION", "settings-audition", scale)
	changed |= settings_check(ctx, "Play a sound when it is clicked", &s.preview_on_click)
	changed |= settings_check(ctx, "Play when moving with the arrow keys", &s.preview_on_keys)
	changed |= settings_check(ctx, "Loop sounds", &s.loop_preview)

	settings_title(ctx, "LIST", "settings-list", scale)
	if ui.row(ctx, key="settings-density", height=(GROUP_KEY_HEIGHT+8)*scale, gap=10, align=.Center) {
		_ = ui.text(ctx, "Rows", key="settings-density-label", size=SIZE_CONTROL, style=ui.layout_style(grow=1))
		key_width := min(88*scale, (width-50*scale)/3)
		if ui.panel(ctx, key="settings-density-group", width=group_width(3, key_width), height=GROUP_KEY_HEIGHT*scale+2*GROUP_PADDING,
			padding=GROUP_PADDING, radius=KEY_RADIUS, stroke=group_outline(), fill=CLEAR) {
			if ui.row(ctx, key="settings-density-keys", height=GROUP_KEY_HEIGHT*scale) {
				for choice in ([3][2]string{{"Compact", "compact"}, {"Comfortable", "comfortable"}, {"Spacious", "spacious"}}) {
					held := s.density == choice[1]
					if key_button(app, ctx, choice[0], choice[1], key_width, GROUP_KEY_HEIGHT*scale,
						{label=choice[0], held=held, radio=true, quiet=true}) && !held {
						s.density, changed = choice[1], true
					}
				}
			}
		}
	}
	changed |= settings_check(ctx, "Waveforms", &s.show_waveforms)
	changed |= settings_check(ctx, "File size", &s.show_size)
	if changed { settings_send(app, s) }

	settings_title(ctx, "SEARCH BY SOUND", "settings-library", scale)
	indexing := app.state.indexing
	if len(app.state.directory) == 0 {
		settings_note(ctx, "Open a folder first.", "settings-library-none")
	} else {
		place := app.state.breadcrumbs[0] if len(app.state.breadcrumbs) > 0 else folder_label(app.state.directory)
		settings_fact(ctx, "Library", place, "settings-library-name", scale)
		status := library_status(app)
		settings_fact(ctx, "Index", status.short, "settings-library-status", scale)
		if report := indexing.report; library_reported(app) {
			settings_fact(ctx, "Indexed", grouped(report.sounds), "settings-report-sounds", scale)
			settings_fact(ctx, "Longer than 4 seconds", grouped(report.too_long), "settings-report-long", scale)
			settings_fact(ctx, "Silent or unusable", grouped(report.skipped), "settings-report-skipped", scale)
			if report.failed == 0 {
				settings_fact(ctx, "Could not be read", "0", "settings-report-failed", scale)
			} else if settings_row(ctx, "Could not be read", fmt.tprintf("%s  ›", grouped(report.failed)), "settings-report-failed", scale) {
				settings_report(app, true)
			}
		}
		if !indexing.active && (!indexing.indexed || indexing.stale_files > 0) {
			label := "Update index" if indexing.indexed else "Index this library"
			if key_button(app, ctx, label, "settings-index", 148*scale, 32*scale, {label=label, tip=INDEX_TIP}) {
				send(app, Command{op="index_sounds"})
			}
		}
	}

	settings_title(ctx, "SHORTCUTS", "settings-shortcuts", scale)
	for shortcut, i in shortcuts { settings_shortcut(ctx, shortcut.does, shortcut.keys, fmt.tprintf("settings-shortcut-%d", i), scale) }

	settings_title(ctx, "ABOUT", "settings-about", scale)
	settings_note(ctx, "Punks, a sample browser. Your files are never changed. The index is kept in a .punks folder inside the library.", "settings-about-text")
}

INDEX_TIP :: "Analyze these sounds once, to search them by sound. Your files are not changed; the index is kept in a .punks folder."

@(private="file")
shortcuts := [?]struct{ does, keys: string }{
	{"Previous or next sound", "Up  Down"},
	{"Play or pause", "Space"},
	{"Find similar, and back", "S"},
	{"Listen to A, the reference", "A"},
	{"Listen to B, the match", "B"},
	{"Use B as the reference", "R"},
	{"Favorite", "F"},
	{"Back and forward", "Alt+Left  Alt+Right"},
	{"Search names", "Ctrl+F"},
	{"Open a folder", "Ctrl+O"},
	{"Zoom the map or the waveform", "+  −"},
	{"Zoom to fit", "0"},
	{"Always on top", "Ctrl+Shift+P"},
	{"Settings", "Ctrl+,"},
	{"Close or clear", "Esc"},
}

@(private="file")
settings_title :: proc(ctx: ^ui.UI, text, key: string, scale: f32, first := false) {
	if !first {
		_ = ui.text(ctx, "", key=fmt.tprintf("%s-space", key), style=ui.layout_style(height=12))
		rule(ctx, fmt.tprintf("%s-rule", key))
		_ = ui.text(ctx, "", key=fmt.tprintf("%s-inset", key), style=ui.layout_style(height=8))
	}
	_ = ui.text(ctx, text, key=key, size=SIZE_META, style=ui.layout_style(height=24*scale), font=.Monospace,
		text_style=alicorn.Text_Style{overflow=.Ellipsis, font_weight=700}, color=ui.rgb(INK))
}

@(private="file")
settings_check :: proc(ctx: ^ui.UI, label: string, value: ^bool, disabled := false) -> bool {
	return ui.checkbox(ctx, label, value, key=alicorn.key_string(label), height=34*text_scale(ctx.runtime), disabled=disabled)
}

@(private="file")
settings_note :: proc(ctx: ^ui.UI, text, key: string) {
	_ = ui.text(ctx, text, key=key, size=SIZE_META, color=ui.rgb(SETTINGS_QUIET), style=ui.layout_style(width=-1))
}

@(private="file")
settings_fact :: proc(ctx: ^ui.UI, name, value, key: string, scale: f32) {
	if ui.row(ctx, key=key, height=28*scale, gap=12, align=.Center, clip=true) {
		_ = ui.text(ctx, name, key="fact-name", size=SIZE_CONTROL, style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		_ = ui.text(ctx, value, key="fact-value", size=SIZE_META, font=.Monospace, color=ui.rgb(SETTINGS_QUIET),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
	}
}

// settings_row is a fact that leads somewhere.
@(private="file")
settings_row :: proc(ctx: ^ui.UI, name, value, key: string, scale: f32) -> bool {
	id, pressed := alicorn.button_begin(ctx, "", key=alicorn.key_string(key),
		style=ui.layout_style(.Row, width=-1, height=28*scale, gap=12, align=.Center, clip=true),
		content_style=alicorn.button_content_style(.Start, .Center, padding_x=0, padding_y=0), variant=.Default)
	if id == 0 { return false }
	_ = alicorn.semantic_description(ctx, .Button, fmt.tprintf("%s, %s", name, value), actions=alicorn.semantic_actions_add({}, .Press))
	_ = alicorn.tooltip(ctx, "Show these files")
	_ = ui.text(ctx, name, key="row-name", size=SIZE_CONTROL, style=ui.layout_style(grow=1), decorative=true,
		text_style=alicorn.Text_Style{overflow=.Ellipsis})
	_ = ui.text(ctx, value, key="row-value", size=SIZE_META, font=.Monospace, color=ui.rgb(PLAY), decorative=true)
	alicorn.button_end(ctx)
	return pressed
}

// settings_shortcut shows keys as caps; two ways to do one thing are two caps.
@(private="file")
settings_shortcut :: proc(ctx: ^ui.UI, name, keys, key: string, scale: f32) {
	if ui.row(ctx, key=key, height=28*scale, gap=6, align=.Center, clip=true) {
		_ = ui.text(ctx, name, key="shortcut-name", size=SIZE_CONTROL, style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		rest := keys
		for i := 0; len(rest) > 0; i += 1 {
			cap := rest
			if at := strings.index(rest, "  "); at >= 0 { cap, rest = rest[:at], rest[at+2:] } else { rest = "" }
			width := max(22*scale, text_width(ctx.runtime, cap, SIZE_LABEL*scale, 400, .Monospace)+12)
			if ui.panel(ctx, key=fmt.tprintf("shortcut-cap-%d", i), width=width, height=20*scale, radius=3,
				fill=ui.rgb(KEY), stroke=ui.border(1, ui.rgb(RULE)), align=.Center, justify=.Center, label="shortcut-cap") {
				_ = ui.text(ctx, cap, key="shortcut-key", size=SIZE_LABEL, font=.Monospace, color=ui.rgb(SETTINGS_QUIET))
			}
		}
	}
}

// settings_files lists what the index could not read. A press shows the file in
// its folder.
@(private="file")
settings_files :: proc(app: ^App, ctx: ^ui.UI, scale: f32) {
	report := app.state.indexing.report
	if !library_reported(app) || report.failed == 0 {
		settings_note(ctx, "Every file could be read.", "settings-files-none")
		return
	}
	if len(report.unreadable) == 0 {
		settings_note(ctx, "Looking…", "settings-files-wait")
		return
	}
	settings_note(ctx, "These may be damaged, or in a form Punks does not play. Nothing was changed.", "settings-files-about")
	for file in report.unreadable {
		id, pressed := alicorn.button_begin(ctx, "", key=alicorn.key_string(file.path),
			style=ui.layout_style(.Column, width=-1, height=44*scale, gap=2, clip=true),
			content_style=alicorn.button_content_style(.Start, .Center, padding_x=0, padding_y=0), variant=.Default)
		if id == 0 { continue }
		name := path_basename(file.path)
		_ = alicorn.semantic_description(ctx, .Button, name, description=file.why, actions=alicorn.semantic_actions_add({}, .Press))
		_ = alicorn.tooltip(ctx, file.path)
		_ = ui.text(ctx, name, key="file-name", size=SIZE_CONTROL, style=ui.layout_style(width=-1), decorative=true,
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		_ = ui.text(ctx, file.why, key="file-why", size=SIZE_META, color=ui.rgb(SETTINGS_QUIET), style=ui.layout_style(width=-1), decorative=true,
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		alicorn.button_end(ctx)
		if pressed {
			separator := `\` if strings.contains(report.library, `\`) else "/"
			reveal(app, strings.concatenate({strings.trim_right(report.library, `/\`), separator, file.path}, context.temp_allocator))
			settings_toggle(app, ctx.runtime)
		}
	}
	if more := report.failed-len(report.unreadable); more > 0 {
		settings_note(ctx, fmt.tprintf("And %s more", grouped(more)), "settings-files-more")
	}
}

// library_reported is whether the report is about the library that is open.
library_reported :: proc(app: ^App) -> bool {
	library := app.state.indexing.report.library
	return len(library) > 0 && strings.has_prefix(app.state.directory, library)
}

// Library_Status is what the index of the library is like. offer names the one
// thing to do about it, or is empty.
Library_Status :: struct {
	text, short, offer: string,
}

library_status :: proc(app: ^App) -> Library_Status {
	indexing := app.state.indexing
	if len(app.state.directory) == 0 { return {} }
	if indexing.active {
		if indexing.total == 0 { return {"Listing sounds…", "Listing sounds…", ""} }
		progress := fmt.tprintf("Indexing %s of %s", grouped(indexing.done), grouped(indexing.total))
		return {progress, progress, ""}
	}
	if !indexing.indexed { return {"", "Not indexed", "Index this folder to search by sound"} }
	if stale := indexing.stale_files; stale > 0 {
		return {fmt.tprintf("%s new or changed sound%s", grouped(stale), "" if stale == 1 else "s"), fmt.tprintf("%s to update", grouped(stale)), "Update"}
	}
	if failed := indexing.report.failed; failed > 0 && library_reported(app) {
		return {fmt.tprintf("%s sound%s couldn't be indexed", grouped(failed), "" if failed == 1 else "s"), "Up to date", ""}
	}
	return {"Library up to date", "Up to date", ""}
}

// grouped writes a count with a comma between its thousands.
grouped :: proc(count: int) -> string {
	if count >= 1_000_000 { return fmt.tprintf("%d,%03d,%03d", count/1_000_000, count/1000%1000, count%1000) }
	if count >= 1000 { return fmt.tprintf("%d,%03d", count/1000, count%1000) }
	return fmt.tprintf("%d", count)
}
