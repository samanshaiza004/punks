package main

import "core:fmt"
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
}

DEFAULT_SETTINGS :: Settings{
	restore_session=true, density="comfortable", preview_on_click=true, preview_on_keys=true, show_waveforms=true,
}

SETTINGS_WIDTH :: 380
SETTINGS_PADDING :: 16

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

settings_toggle :: proc(app: ^App, rt: ^alicorn.Runtime, from_keyboard := false) {
	app.settings_open = !app.settings_open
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
	if close, found := alicorn.node_by_key(rt, alicorn.key_string("settings-close"), .Button); found { _ = alicorn.focus(rt, close) }
}

// settings_pointer closes the drawer when the dimmed part is pressed.
settings_pointer :: proc(app: ^App, window: ui.Application_Context, event: ui.Pointer_Event, target: alicorn.Node_ID) {
	if !app.settings_open || event.kind != .Down { return }
	if app.settings_scrim == 0 || target != app.settings_scrim || event.x >= app.settings_left { return }
	settings_toggle(app, ui.runtime_of(window))
	ui.invalidate(window, "the settings were left")
}

render_settings_gear :: proc(app: ^App, ctx: ^ui.UI) {
	id, pressed := alicorn.icon_button(ctx, "Settings", .Settings, key=alicorn.key_string("settings-gear"),
		style=ui.layout_style(width=32, height=30), variant=.Default, selected=app.settings_open)
	_ = alicorn.tooltip(ctx, "Settings (Ctrl+,)")
	if id != 0 && pressed { settings_toggle(app, ctx.runtime) }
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
	width := min(SETTINGS_WIDTH*min(scale, 1.3), bounds.w)
	app.settings_left = bounds.w-width

	dim := ui.box(ctx, key="settings-dim", width=bounds.w, height=height, fill=ui.Color{0, 0, 0, 0.42})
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
			_ = ui.text(ctx, "", key="settings-heading-inset", style=ui.layout_style(width=SETTINGS_PADDING-8))
			_ = ui.text(ctx, "Settings", key="settings-title", size=SIZE_NAME, style=ui.layout_style(grow=1),
				text_style=alicorn.Text_Style{font_weight=700, overflow=.Ellipsis})
			if ui.icon_button(ctx, "Close settings", .Close, key="settings-close", style=ui.layout_style(width=32, height=32), variant=.Default) {
				settings_toggle(app, rt)
			}
			_ = alicorn.tooltip(ctx, "Close (Esc)")
			_ = ui.text(ctx, "", key="settings-heading-end", style=ui.layout_style(width=0))
		}
		rule(ctx, "settings-heading-rule")
		if ui.scroll_column(ctx, "Settings list", key="settings-scroll") {
			if ui.column(ctx, key="settings-body", padding=SETTINGS_PADDING, gap=6) { settings_groups(app, ctx, width-2*SETTINGS_PADDING-alicorn.SCROLLBAR_THICKNESS, scale) }
		}
	}
	_ = alicorn.position_child(ctx, drawer, alicorn.positioned(app.settings_left, top))
}

@(private="file")
settings_groups :: proc(app: ^App, ctx: ^ui.UI, width, scale: f32) {
	s := settings_now(app)
	changed := false

	settings_title(ctx, "GENERAL", "settings-general", scale, first=true)
	changed |= settings_check(ctx, "Open the last tabs at startup", &s.restore_session)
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
		if summary := index_summary(app); len(summary) > 0 { settings_note(ctx, summary, "settings-library-report") }
		if !indexing.active && (!indexing.indexed || indexing.stale_files > 0) {
			label := "Update index" if indexing.indexed else "Index this library"
			if key_button(app, ctx, label, "settings-index", 148*scale, 32*scale, {label=label, tip=INDEX_TIP}) {
				send(app, Command{op="index_sounds"})
			}
		}
	}

	settings_title(ctx, "SHORTCUTS", "settings-shortcuts", scale)
	for shortcut, i in shortcuts { settings_fact(ctx, shortcut.does, shortcut.keys, fmt.tprintf("settings-shortcut-%d", i), scale) }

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
	{"Settings", "Ctrl+,"},
	{"Close or clear", "Esc"},
}

@(private="file")
settings_title :: proc(ctx: ^ui.UI, text, key: string, scale: f32, first := false) {
	if !first { _ = ui.text(ctx, "", key=fmt.tprintf("%s-space", key), style=ui.layout_style(height=10)) }
	_ = panel_label(ctx, text, key, ui.layout_style(height=20*scale))
}

@(private="file")
settings_check :: proc(ctx: ^ui.UI, label: string, value: ^bool) -> bool {
	return ui.checkbox(ctx, label, value, key=alicorn.key_string(label), height=30*text_scale(ctx.runtime))
}

@(private="file")
settings_note :: proc(ctx: ^ui.UI, text, key: string) {
	_ = ui.text(ctx, text, key=key, size=SIZE_META, color=ui.rgb(INK_2), style=ui.layout_style(width=-1))
}

@(private="file")
settings_fact :: proc(ctx: ^ui.UI, name, value, key: string, scale: f32) {
	if ui.row(ctx, key=key, height=24*scale, gap=12, align=.Center, clip=true) {
		_ = ui.text(ctx, name, key="fact-name", size=SIZE_CONTROL, style=ui.layout_style(grow=1),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
		_ = ui.text(ctx, value, key="fact-value", size=SIZE_META, font=.Monospace, color=ui.rgb(INK_2),
			text_style=alicorn.Text_Style{overflow=.Ellipsis})
	}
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
	if failed := indexing.report.failed; failed > 0 {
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
