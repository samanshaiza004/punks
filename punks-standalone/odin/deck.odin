package main

import "core:fmt"
import "core:math"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

WAVEFORM_HEIGHT :: 100
WAVEFORM_BARS :: 512

audition_playback_progress :: proc(playback: Playback) -> (fraction: f32, available: bool) {
	if playback.status != "playing" && playback.status != "paused" { return }
	if playback.duration <= 0 || math.is_nan(playback.duration) || math.is_inf(playback.duration) ||
		math.is_nan(playback.position) || math.is_inf(playback.position) {
		return
	}
	position := clamp(playback.position, 0, playback.duration)
	return f32(position/playback.duration), true
}

audition_line_shape :: proc(start, end: [2]f32) -> alicorn.Surface_Shape {
	dx, dy := end[0]-start[0], end[1]-start[1]
	return alicorn.surface_shape_cubic_bezier({
		start,
		{start[0]+dx/3, start[1]+dy/3},
		{start[0]+2*dx/3, start[1]+2*dy/3},
		end,
	})
}

audition_play_pause_button :: proc(
	ctx: ^ui.UI,
	label: string,
	disabled, playing: bool,
	progress: f32,
	diameter: f32,
) -> (id: alicorn.Node_ID, activated: bool) {
	if ctx == nil || ctx.runtime == nil || diameter <= 0 { return }
	progress_value := clamp(progress, 0, 1)
	id, activated = alicorn.button_begin(
		ctx,
		label,
		key=alicorn.key_string("audition-start-pause"),
		style=ui.layout_style(.Column, width=diameter, height=diameter, align=.Center, justify=.Center),
		state=alicorn.Button_State{disabled=disabled},
		content_style=alicorn.button_content_style(.Center, .Center, padding_x=0, padding_y=0),
		presentation=.Custom,
		pointer_hit_shape=.Circle,
	)
	if id == 0 { return }
	if progress_value > 0 {
		_ = alicorn.semantic_augment(ctx,
			description=fmt.tprintf("Playback progress %.0f percent", f64(progress_value*100)))
	}

	columns := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	rows := [1]alicorn.Grid_Track{alicorn.grid_fraction(1)}
	transparent := ui.Color{0, 0, 0, 0}
	grid := alicorn.grid_begin(ctx, alicorn.key_string("audition-play-layers"), columns[:], rows[:],
		style=ui.layout_style(width=diameter, height=diameter), label="audition playback control")
	if grid != 0 {
		full_style := ui.layout_style(width=diameter, height=diameter)
		face := alicorn.surface_begin(ctx, .Subtle_Surface,
			key=alicorn.key_string("audition-play-face"), style=full_style,
			shape=alicorn.surface_shape_circle(), fill=alicorn.style_color(ctx, .Subtle_Surface),
			label="playback control face")
		// Variant C: a private multi-stop radial highlight on the existing face.
		play_gradient := alicorn.issue248_radial_gradient{
			center={0.32, 0.24}, radii={0.68, 0.68}, count=3,
		}
		play_gradient.stops[0] = {position=0.0, color=ui.rgb(0x76988A)}
		play_gradient.stops[1] = {position=0.38, color=ui.rgb(0x43534D)}
		play_gradient.stops[2] = {position=1.0, color=alicorn.style_color(ctx, .Subtle_Surface)}
		_ = alicorn.issue248_surface_radial_gradient_set(ctx.runtime, face, play_gradient)
		_ = alicorn.visual_part_attach(ctx, face, id, alicorn.visual_part_core(.Surface))
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, face, 0, 0)

		hover := alicorn.surface_begin(ctx, .Accent_Hover,
			key=alicorn.key_string("audition-play-hover"), style=full_style,
			shape=alicorn.surface_shape_arc(-1.5707963, 6.2831853, radius=0.46),
			fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Accent_Hover), width=1.5},
			label="playback hover ring")
		_ = alicorn.visual_part_attach(ctx, hover, id, alicorn.visual_part_core(.Overlay), .Owner_Hovered)
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, hover, 0, 0)

		track := alicorn.surface_begin(ctx, .Border,
			key=alicorn.key_string("audition-play-track"), style=full_style,
			shape=alicorn.surface_shape_arc(-1.5707963, 6.2831853, radius=0.46),
			fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Border), width=2},
			label="playback progress track")
		_ = alicorn.visual_part_attach(ctx, track, id, alicorn.visual_part_core(.Indicator))
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, track, 0, 0)

		if progress_value > 0 {
			sweep := max(0.0001, 6.2831853*progress_value)
			progress_arc := alicorn.surface_begin(ctx, .Accent,
				key=alicorn.key_string("audition-play-progress"), style=full_style,
				shape=alicorn.surface_shape_arc(-1.5707963, sweep, radius=0.46),
				fill=transparent,
				stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Accent), width=2.8},
				label="playback progress")
			_ = alicorn.visual_part_attach(ctx, progress_arc, id, alicorn.visual_part_core(.Selected_Indicator))
			alicorn.surface_end(ctx)
			_ = alicorn.grid_cell(ctx, progress_arc, 0, 0)
		}

		focus_ring := alicorn.surface_begin(ctx, .Focus,
			key=alicorn.key_string("audition-play-focus"), style=full_style,
			shape=alicorn.surface_shape_circle(), fill=transparent,
			stroke=alicorn.Paint_Stroke{color=alicorn.style_color(ctx, .Focus), width=2},
			stroke_placement=.Inside,
			label="keyboard focus ring")
		_ = alicorn.visual_part_attach(ctx, focus_ring, id,
			alicorn.visual_part_core(.Focus_Indicator), .Owner_Focus_Visible)
		alicorn.surface_end(ctx)
		_ = alicorn.grid_cell(ctx, focus_ring, 0, 0)

		glyph_color := alicorn.style_color(ctx, .Text)
		if disabled { glyph_color = alicorn.style_color(ctx, .Muted_Text) }
		glyph_style := ui.layout_style(width=diameter, height=diameter)
		if playing {
			pause_id := alicorn.container_begin(ctx, .Container, key=alicorn.key_string("audition-pause-glyph"),
				style=ui.layout_style(.Row, width=18, height=20, gap=5, align=.Center, justify=.Center),
				label="pause symbol")
			if pause_id != 0 {
				for index in 0..<2 {
					bar := alicorn.surface_begin(ctx, .Text,
						key=alicorn.key_u64(u64(index+1)),
						style=ui.layout_style(.Column, width=4, height=17),
						shape=alicorn.surface_shape_uniform_corner_radius(2),
						fill=glyph_color, label="pause bar")
					_ = bar
					alicorn.surface_end(ctx)
				}
				alicorn.container_end(ctx)
				_ = alicorn.grid_cell(ctx, pause_id, 0, 0, align_x=.Center, align_y=.Center)
			}
		} else {
			triangle := [3][2]f32{{0.41, 0.29}, {0.41, 0.71}, {0.66, 0.5}}
			for index in 0..<3 {
				line := alicorn.surface_begin(ctx, .Text,
					key=alicorn.key_u64(u64(index+1)), style=glyph_style,
					shape=audition_line_shape(triangle[index], triangle[(index+1)%3]),
					fill=transparent,
					stroke=alicorn.Paint_Stroke{color=glyph_color, width=3.2},
					label="play symbol stroke")
				alicorn.surface_end(ctx)
				_ = alicorn.grid_cell(ctx, line, 0, 0)
			}
		}
		alicorn.grid_end(ctx)
	}
	alicorn.button_end(ctx)
	return
}

render_audio_deck :: proc(app: ^App, ctx: ^ui.UI) {
	layout := audition_layout(app, ctx)
	deck_inset := punks_style_length(ctx, app.style_roles.deck_inset, 12)
	if ui.panel(
		ctx,
		key=alicorn.key_string("audition-deck"),
		sizing=ui.sizing(height=ui.logical(layout.height)),
		padding=deck_inset,
		gap=layout.gap,
		clip=true,
		radius=5,
		stroke=ui.border(1, alicorn.style_color(ctx, .Border)),
		label="Audition",
		material=alicorn.MATERIAL_FLAT,
	) {
		// Variant C replaces the baseline bevel with a private, owner-relative
		// three-stop surface gradient and one independently tuned soft shadow.
		deck_owner := alicorn.current_node_parent(ctx)
		deck_gradient := alicorn.Issue248_Linear_Gradient{
			kind=.Linear, axis=.Vertical, count=3,
		}
		deck_gradient.stops[0] = {position=0.0, color=ui.rgb(0x283335)}
		deck_gradient.stops[1] = {position=0.52, color=ui.rgb(0x20292B)}
		deck_gradient.stops[2] = {position=1.0, color=ui.rgb(0x171E20)}
		_ = alicorn.issue248_surface_gradient_set(ctx.runtime, deck_owner, deck_gradient)
		deck_shadow := alicorn.Issue248_Surface_Effect_Stack{count=1}
		deck_shadow.layers[0] = alicorn.Issue248_Surface_Effect_Layer{
			kind=.Outer_Shadow,
			color=ui.Color{0.015, 0.024, 0.026, 0.46},
			offset={0, 2}, softness=6, strength=0.56,
		}
		_ = alicorn.issue248_surface_effect_stack_set(ctx.runtime, deck_owner, deck_shadow)
		// Preserve main's restrained accent line as positioned decoration. It
		// stays inside the panel's top padding and doesn't alter the deck layout.
		deck_highlight_color := alicorn.style_color(ctx, .Accent)
		deck_highlight_color.a *= 0.34
		deck_highlight := alicorn.surface_begin(
			ctx,
			alicorn.surface_core_color_role(.Accent),
			key=alicorn.key_string("audition-deck-highlight"),
			style=ui.layout_style(.Row, width=-1, height=2),
			shape=alicorn.Surface_Shape{kind=.Rounded_Rectangle, corner_radius=1},
			fill=deck_highlight_color,
			label="audition-deck-highlight",
		)
		alicorn.surface_end(ctx)
		if deck_highlight != 0 {
			_ = alicorn.position_child(ctx, deck_highlight,
				alicorn.positioned(0, 1-deck_inset, width_mode=.Fill_Available, clip=true))
		}
		if ui.row(ctx, key="audition-track-info", height=layout.header, gap=10, align=.Center, clip=true, label="audition-track-info") {
			name := app.state.selected.name
			source := app.state.selected.path
			if len(app.state.waveform_file) > 0 && waveform_ready(app) { source = app.state.waveform_file; name = path_basename(source) }
			if app.state.playback.status == "loading" && len(app.state.playback.file) > 0 {
				source = app.state.playback.file
				name = path_basename(source)
			}
			deck := app_audition_view(app).deck
			if deck == .Load_Failed {
				source = app.state.error_file
				name = path_basename(source)
			}
			if len(name) == 0 { name = "Select an audio file" }
			indicator_color := alicorn.style_color(ctx, .Muted_Text)
			indicator_opacity := f64(0.38)
			switch deck {
			case .Playing:
				indicator_color = punks_style_color(ctx, app.style_roles.active_status, alicorn.style_color(ctx, .Accent))
				indicator_opacity = 1
			case .Paused:
				indicator_color = alicorn.style_color(ctx, .Accent_Hover)
				indicator_opacity = 0.72
			case .Loading, .Seeking:
				indicator_color = alicorn.style_color(ctx, .Accent_Hover)
				indicator_opacity = 0.82
			case .Load_Failed:
				indicator_color = alicorn.style_color(ctx, .Danger)
				indicator_opacity = 1
			case .Nothing_Selected, .Ready:
			}
			indicator := ui.box(ctx, key=alicorn.key_string("audition-status-indicator"),
				size=10, fill=indicator_color, radius=5)
			intent := ui.Motion_Intent.Settle
			if !app.status_indicator_initialized {
				intent = .Snap
				app.status_indicator_initialized = true
			}
			_ = ui.motion(ctx, indicator,
				ui.Motion_Target{opacity=indicator_opacity, has_opacity=true}, intent)
			_ = ui.text(ctx, name, key="audition-track-name", size=17,
				style=ui.layout_style(grow=1), text_style=alicorn.Text_Style{overflow=.Ellipsis})
			_ = alicorn.tooltip(ctx, source if len(source) > 0 else name)
			metadata := ""
			if source == app.state.selected.path && len(app.state.selected.format) > 0 {
				metadata = fmt.tprintf("%s %s", app.state.selected.format, format_bytes(app.state.selected.size))
			}
			_ = ui.text(ctx, metadata, key="audition-track-metadata",
				style=ui.layout_style(width=120*layout.text_scale),
				text_style=alicorn.Text_Style{overflow=.Ellipsis}, color=alicorn.style_color(ctx, .Muted_Text))
			if len(metadata) > 0 { _ = alicorn.tooltip(ctx, metadata) }
		}
		render_waveform(app, ctx, layout)
		if ui.row(ctx, key="audition-transport", height=layout.transport, gap=8, align=.Center, clip=true, label="audition-transport") {
			if ui.button(
				ctx,
				"Previous",
				key=alicorn.key_string("audition-previous"),
				width=78,
				height=layout.transport,
				state=ui.Button_State{disabled=len(app.state.selected.id) == 0},
				variant=.Quiet,
			) {
				send(app, Command{op="step", delta=-1, audition=true})
			}
			playing := app.state.playback.status == "playing"
			paused := app.state.playback.status == "paused"
			loading := app.state.playback.status == "loading"
			play_label := "Start"
			play_op := "play"
			play_disabled := len(app.state.selected.id) == 0 || app.state.selected.directory
			if playing {
				play_label = "Pause"
				play_op = "pause"
				play_disabled = false
			} else if paused {
				play_op = "resume"
				play_disabled = false
			} else if loading {
				play_disabled = true
			}
			progress, progress_available := audition_playback_progress(app.state.playback)
			if !progress_available { progress = 0 }
			if _, clicked := audition_play_pause_button(
				ctx, play_label, play_disabled, playing, progress, layout.play_control,
			); clicked {
				send(app, Command{op=play_op})
			}
			if ui.button(
				ctx,
				"Stop",
				key=alicorn.key_string("audition-stop"),
				width=60,
				height=layout.transport,
				state=ui.Button_State{disabled=app.state.playback.status == "idle"},
				variant=.Quiet,
			) {
				send(app, Command{op="stop"})
			}
			if ui.button(
				ctx,
				"Next",
				key=alicorn.key_string("audition-next"),
				width=66,
				height=layout.transport,
				// With nothing selected, the backend steps to the first row.
				state=ui.Button_State{disabled=app.state.total == 0},
				variant=.Quiet,
			) {
				send(app, Command{op="step", delta=1, audition=true})
			}
			// Where it would not fit, the row menu and S still offer it.
			if f32(app.viewport_width) >= 600*layout.text_scale {
				if ui.button(
					ctx,
					"Find similar",
					key=alicorn.key_string("audition-find-similar"),
					width=100*layout.text_scale,
					height=layout.transport,
					state=ui.Button_State{disabled=!can_find_similar(app)},
					variant=.Quiet,
				) {
					find_similar(app, audition_path(app))
				}
				_ = alicorn.tooltip(ctx, "Find sounds like this one (S)")
			}
		}
		if ui.row(ctx, key="audition-volume-row", height=layout.volume, gap=8, align=.Center, clip=true, label="audition-volume-row") {
			volume := app.state.volume
			if ui.slider_f32(
				ctx,
				"Volume",
				&volume,
				0,
				1,
				step=0.01,
				key=alicorn.key_string("audition-volume"),
				height=layout.volume,
				grow=1,
			) {
				send(app, Command{op="volume", value=volume})
			}
			_ = ui.text(
				ctx,
				fmt.tprintf("%.0f%%", f64(volume*100)),
				key="audition-volume-value",
				style=ui.layout_style(width=42*layout.text_scale),
				text_style=alicorn.Text_Style{overflow=.Ellipsis},
				color=alicorn.style_color(ctx, .Muted_Text),
			)
		}
	}
}
