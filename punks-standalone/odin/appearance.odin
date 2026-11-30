package main

import alicorn "alicorn:runtime"
import ui "alicorn:ui"

Punks_Relief_Materials :: struct {
	recessed, mounted: alicorn.Material_ID,
}

Punks_Style_Roles :: struct {
	waveform_peak: alicorn.Style_Extension_Color_Role_ID,
	waveform_quiet: alicorn.Style_Extension_Color_Role_ID,
	active_status: alicorn.Style_Extension_Color_Role_ID,
	workspace_inset: alicorn.Style_Extension_Length_Role_ID,
	pane_gap: alicorn.Style_Extension_Length_Role_ID,
	deck_inset: alicorn.Style_Extension_Length_Role_ID,
	selection_rail: alicorn.Visual_Part_ID,
}

punks_styles_ensure :: proc(app: ^App, rt: ^alicorn.Runtime) {
	if app.theme != 0 { return }
	app.style_roles = Punks_Style_Roles{
		waveform_peak=alicorn.style_extension_color_role_id("punks.audio", "waveform_peak"),
		waveform_quiet=alicorn.style_extension_color_role_id("punks.audio", "waveform_quiet"),
		active_status=alicorn.style_extension_color_role_id("punks.audio", "active_status"),
		workspace_inset=alicorn.style_extension_length_role_id("punks.layout", "workspace_inset"),
		pane_gap=alicorn.style_extension_length_role_id("punks.layout", "pane_gap"),
		deck_inset=alicorn.style_extension_length_role_id("punks.layout", "deck_inset"),
		selection_rail=alicorn.visual_part_extension_id("punks.library", "selection_rail"),
	}
	app.materials.recessed = alicorn.style_material_register(rt, alicorn.Style_Material{
		kind=.Analytic_Relief, bevel_width=3, bevel_strength=0.95,
		inner_shadow_strength=0.85,
	})
	app.materials.mounted = alicorn.style_material_register(rt, alicorn.Style_Material{
		kind=.Analytic_Relief, bevel_width=2, bevel_strength=0.95,
		inner_shadow_strength=0.5, outer_shadow_strength=0.65, outer_shadow_radius=4,
	})
	app.theme = alicorn.style_theme_register(rt, punks_theme(app.materials, app.style_roles))
}

punks_theme :: proc(materials: Punks_Relief_Materials, roles: Punks_Style_Roles) -> alicorn.Style_Theme {
	theme := alicorn.DEFAULT_STYLE_THEME
	// Punks uses a deep graphite base with a cool mint signal color. Every
	// semantic core role is backed by a theme-local typed token so the palette
	// can be inspected and replaced without changing component code.
	theme.colors[int(alicorn.Style_Color_Role.Window_Background)] = ui.rgb(0x111719)
	theme.colors[int(alicorn.Style_Color_Role.Surface)] = ui.rgb(0x1B2224)
	theme.colors[int(alicorn.Style_Color_Role.Subtle_Surface)] = ui.rgb(0x252E30)
	theme.colors[int(alicorn.Style_Color_Role.Editor_Background)] = ui.rgb(0x151C1E)
	theme.colors[int(alicorn.Style_Color_Role.Text)] = ui.rgb(0xEAF1ED)
	theme.colors[int(alicorn.Style_Color_Role.Muted_Text)] = ui.rgb(0xA0AEAA)
	theme.colors[int(alicorn.Style_Color_Role.Accent)] = ui.rgb(0x74D7B0)
	theme.colors[int(alicorn.Style_Color_Role.Accent_Hover)] = ui.rgb(0x9BE8C8)
	theme.colors[int(alicorn.Style_Color_Role.Accent_Pressed)] = ui.rgb(0x4DB48F)
	theme.colors[int(alicorn.Style_Color_Role.Accent_Text)] = ui.rgb(0x102019)
	theme.colors[int(alicorn.Style_Color_Role.Selection)] = ui.Color{0.455, 0.843, 0.690, 0.24}
	theme.colors[int(alicorn.Style_Color_Role.Focus)] = ui.rgb(0xB0F3D6)
	theme.colors[int(alicorn.Style_Color_Role.Border)] = ui.rgb(0x3B494A)
	theme.colors[int(alicorn.Style_Color_Role.Scrollbar_Track)] = ui.rgb(0x151C1E)
	theme.colors[int(alicorn.Style_Color_Role.Scrollbar_Thumb)] = ui.rgb(0x5A6B69)

	theme.color_tokens = make([]alicorn.Color, 18, allocator=context.temp_allocator)
	theme.color_tokens[0], theme.color_tokens[1] = ui.rgb(0x111719), ui.rgb(0x1B2224)
	theme.color_tokens[2], theme.color_tokens[3] = ui.rgb(0x252E30), ui.rgb(0x151C1E)
	theme.color_tokens[4], theme.color_tokens[5] = ui.rgb(0xEAF1ED), ui.rgb(0xA0AEAA)
	theme.color_tokens[6], theme.color_tokens[7] = ui.rgb(0x74D7B0), ui.rgb(0x9BE8C8)
	theme.color_tokens[8], theme.color_tokens[9] = ui.rgb(0x4DB48F), ui.rgb(0x102019)
	theme.color_tokens[10], theme.color_tokens[11] = ui.Color{0.455, 0.843, 0.690, 0.24}, ui.rgb(0xB0F3D6)
	theme.color_tokens[12], theme.color_tokens[13] = ui.rgb(0x3B494A), ui.rgb(0x151C1E)
	theme.color_tokens[14], theme.color_tokens[15] = ui.rgb(0x5A6B69), ui.rgb(0xB9F6D8)
	theme.color_tokens[16], theme.color_tokens[17] = ui.rgb(0x1B2324), ui.rgb(0x8BE4BF)
	for role, token in ([15]alicorn.Style_Color_Role{
		.Window_Background, .Surface, .Subtle_Surface, .Editor_Background,
		.Text, .Muted_Text, .Accent, .Accent_Hover, .Accent_Pressed, .Accent_Text,
		.Selection, .Focus, .Border, .Scrollbar_Track, .Scrollbar_Thumb,
	}) {
		theme.core_color_tokens[int(role)] = alicorn.Style_Color_Token_ID(token+1)
	}
	theme.color_token_provenance = make([]alicorn.Style_Token_Provenance, 18, allocator=context.temp_allocator)
	theme.color_token_provenance[0] = {id=1, name="graphite.canvas"}
	theme.color_token_provenance[1] = {id=2, name="graphite.surface"}
	theme.color_token_provenance[2] = {id=3, name="graphite.raised"}
	theme.color_token_provenance[3] = {id=4, name="graphite.inset"}
	theme.color_token_provenance[4] = {id=5, name="ink.primary"}
	theme.color_token_provenance[5] = {id=6, name="ink.muted"}
	theme.color_token_provenance[6] = {id=7, name="signal.mint"}
	theme.color_token_provenance[7] = {id=8, name="signal.mint_hover"}
	theme.color_token_provenance[8] = {id=9, name="signal.mint_pressed"}
	theme.color_token_provenance[9] = {id=10, name="signal.ink"}
	theme.color_token_provenance[10] = {id=11, name="signal.selection"}
	theme.color_token_provenance[11] = {id=12, name="signal.focus"}
	theme.color_token_provenance[12] = {id=13, name="line.subtle"}
	theme.color_token_provenance[13] = {id=14, name="graphite.track"}
	theme.color_token_provenance[14] = {id=15, name="graphite.thumb"}
	theme.color_token_provenance[15] = {id=16, name="signal.waveform_peak"}
	theme.color_token_provenance[16] = {id=17, name="signal.waveform_quiet"}
	theme.color_token_provenance[17] = {id=18, name="signal.active_status"}
	theme.length_tokens = make([]alicorn.Style_Length, 3, allocator=context.temp_allocator)
	theme.length_tokens[0] = alicorn.Style_Length{logical_units=14}
	theme.length_tokens[1] = alicorn.Style_Length{logical_units=10}
	theme.length_tokens[2] = alicorn.Style_Length{logical_units=14}
	theme.length_token_provenance = make([]alicorn.Style_Token_Provenance, 3, allocator=context.temp_allocator)
	theme.length_token_provenance[0] = {id=1, name="layout.workspace_inset"}
	theme.length_token_provenance[1] = {id=2, name="layout.pane_gap"}
	theme.length_token_provenance[2] = {id=3, name="layout.deck_inset"}
	theme.extension_color_roles = make([]alicorn.Style_Extension_Color_Role_Binding, 3, allocator=context.temp_allocator)
	theme.extension_color_roles[0] = {role=roles.waveform_peak, token=alicorn.Style_Color_Token_ID(16)}
	theme.extension_color_roles[1] = {role=roles.waveform_quiet, token=alicorn.Style_Color_Token_ID(17)}
	theme.extension_color_roles[2] = {role=roles.active_status, token=alicorn.Style_Color_Token_ID(18)}
	theme.extension_color_role_provenance = make([]alicorn.Style_Extension_Color_Role_Provenance, 3, allocator=context.temp_allocator)
	theme.extension_color_role_provenance[0] = {role=roles.waveform_peak, name="Audio waveform peak"}
	theme.extension_color_role_provenance[1] = {role=roles.waveform_quiet, name="Audio waveform quiet"}
	theme.extension_color_role_provenance[2] = {role=roles.active_status, name="Playback active"}
	theme.extension_length_roles = make([]alicorn.Style_Extension_Length_Role_Binding, 3, allocator=context.temp_allocator)
	theme.extension_length_roles[0] = {role=roles.workspace_inset, token=alicorn.Style_Length_Token_ID(1)}
	theme.extension_length_roles[1] = {role=roles.pane_gap, token=alicorn.Style_Length_Token_ID(2)}
	theme.extension_length_roles[2] = {role=roles.deck_inset, token=alicorn.Style_Length_Token_ID(3)}
	theme.extension_length_role_provenance = make([]alicorn.Style_Extension_Length_Role_Provenance, 3, allocator=context.temp_allocator)
	theme.extension_length_role_provenance[0] = {role=roles.workspace_inset, name="Workspace inset"}
	theme.extension_length_role_provenance[1] = {role=roles.pane_gap, name="Pane gap"}
	theme.extension_length_role_provenance[2] = {role=roles.deck_inset, name="Audition deck inset"}

	theme.slider_recipe = alicorn.DEFAULT_SLIDER_RECIPE
	theme.slider_recipe.track.surface_role = .Editor_Background
	theme.slider_recipe.track.border_role = .Border
	theme.slider_recipe.fill.surface_role = .Accent
	theme.slider_recipe.fill.border_role = .Accent
	theme.slider_recipe.thumb.surface_role = .Text
	theme.slider_recipe.thumb.border_role = .Accent
	theme.slider_recipe.thumb.hovered = alicorn.Control_Part_Transform{
		surface_role=.Accent_Hover, surface_mix=0.24,
		border_role=.Accent_Hover, border_mix=0.6,
	}
	theme.slider_recipe.focus_role = .Focus
	theme.control_metrics.slider.preferred_height = 32
	theme.control_metrics.slider.minimum_hit_height = 40

	for variant in ([?]alicorn.Button_Variant{.Default, .Primary, .Toolbar, .Tab, .Quiet}) {
		recipe := &theme.button_recipes.recipes[int(variant)]
		radius := f32(7)
		recipe.shape = alicorn.Surface_Shape{kind=.Rounded_Rectangle, corner_radius=radius}
		if variant == .Primary || variant == .Default {
			recipe.rest_surface = {defined=true, material=materials.mounted, physical_height=0.75}
			recipe.pressed_surface = {defined=true, material=materials.recessed, physical_height=-0.5}
		} else {
			recipe.rest_surface = {}
			recipe.pressed_surface = {}
		}
	}
	return theme
}

punks_style_color :: proc(ctx: ^ui.UI, role: alicorn.Style_Extension_Color_Role_ID, fallback: alicorn.Color) -> alicorn.Color {
	if ctx == nil || ctx.runtime == nil { return fallback }
	color, found := alicorn.style_environment_extension_color(ctx.runtime, ctx.runtime.style_environment, role)
	if found { return color }
	return fallback
}

punks_style_length :: proc(ctx: ^ui.UI, role: alicorn.Style_Extension_Length_Role_ID, fallback: f32) -> f32 {
	if ctx == nil || ctx.runtime == nil { return fallback }
	value, found := alicorn.style_extension_length(ctx.runtime, ctx.runtime.style_environment.theme, role)
	if found { return value.logical_units }
	return fallback
}
