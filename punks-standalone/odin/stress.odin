package main

// Temporary sustained-acceptance harness for the WebGPU-default experiment.
// It drives Punks through its own Caliber command path, prints machine-readable
// `punks_stress` lines for external memory/audio metering, and quits when the
// selected workload finishes. No production path calls anything here.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import alicorn "alicorn:runtime"
import ui "alicorn:ui"

Stress_Mode :: enum {
	None,
	Play,
	Audition,
	Similar,
	Scroll,
	ZoomPan,
	Scrub,
}

Stress_State :: struct {
	mode:            Stress_Mode,
	count:           int,
	seconds:         f64,
	report_ms:       int,
	stage:           int,
	started:         time.Time,
	last_report:     time.Time,
	stage_started:   time.Time,
	play_started:    time.Time,
	search_started:  time.Time,
	finished:        bool,
	complete:        bool,
	failure:         string,

	// The row being driven this cycle. Fixed buffers outlive state arenas.
	target_id:       [256]u8,
	target_id_len:   int,
	target_path:     [4096]u8,
	target_path_len: int,
	target_name:     [256]u8,
	target_name_len: int,
	target_index:    int,
	target_request:  u64,
	target_stale:    bool,
	target_missed:   bool,
	target_retried:  bool,
	status_code:     int,

	// Playback
	played:           bool,
	continue_long:    bool,
	window_seeks:     int,
	seek_started:     time.Time,
	seek_target:      f64,
	next_seek_at:     f64,
	max_gap_ms:       f64,
	stop_requested:   bool,
	natural_end:      bool,
	premature_end:    bool,
	last_position:    f64,
	last_position_at: time.Time,
	max_stall_ms:     f64,
	last_error_shown: string,

	seen_revision: u64,
	last_revision_at: time.Time,

	// Counters captured for the idle-settle check.
	settle_snapshotted: bool,
	settle_frames:  u64,
	settle_submits: u64,
	settle_builds:  u64,
	settle_surface: u64,
	settle_geo:     u64,
	settle_created: u64,

	// Audition
	cursor:        int,
	attempted:     int,
	cycles:        int,
	waits:         int,
	misses:        int,
	stale_previews: int,
	mismatches:    int,
	wait_sum_ms:   f64,
	wait_max_ms:   f64,
	request_id:    u64,
	burst_done:    bool,

	// Similar
	search_index:  int,
	search_part:   int,
	search_has_reference: bool,
	index_sent:    bool,
	index_request: u64,
	search_sum_ms: f64,
	search_max_ms: f64,

	// Scroll
	scroll_step:       int,
	scroll_row:        int,
	scroll_dir:        int,
	scroll_prev_builds: u64,
	scroll_sum_ms:     f64,
	scroll_max_ms:     f64,
	scroll_thumb_max:  int,
	scroll_prev_window_rev: u64,

	// Zoom/pan
	zp_step:          int,
	zp_sum_ms:        f64,
	zp_max_ms:        f64,
	zp_max_head_err:  f32,
	zp_checks:        int,
	zp_geo_updates:   u64,
	zp_start_position: f64,
	zp_last_position:  f64,
	zp_prev_builds:   u64,

	// Scrub / seek latency samples (also used for audition P95).
	latencies:        [1024]f64,
	latency_count:    int,
	in_p50_ms:        f64,
	in_p95_ms:        f64,
	in_max_ms:        f64,
	out_p50_ms:       f64,
	out_p95_ms:       f64,
	out_max_ms:       f64,
	scrub_step:       int,
	scrub_target:     f64,
	scrub_last_target: f64,
	scrub_settle_ms:  f64,
	scrub_burst_ms:   f64,
	scrub_latest_ok:  bool,
	scrub_errors:     int,
}

stress_mode_name :: proc(mode: Stress_Mode) -> string {
	switch mode {
	case .None: return "none"
	case .Play: return "play"
	case .Audition: return "audition"
	case .Similar: return "similar"
	case .Scroll: return "scroll"
	case .ZoomPan: return "zoompan"
	case .Scrub: return "scrub"
	}
	return "unknown"
}

stress_parse_int :: proc(text: string, fallback: int) -> int {
	value := 0
	if len(text) == 0 { return fallback }
	for c in text {
		if c < '0' || c > '9' { return fallback }
		value = value*10 + int(c-'0')
	}
	return value
}

stress_parse_float :: proc(text: string, fallback: f64) -> f64 {
	value, ok := strconv_parse_float(text)
	return value if ok else fallback
}

// Minimal decimal float parser so the harness does not depend on core:strconv
// details across Odin revisions.
strconv_parse_float :: proc(text: string) -> (value: f64, ok: bool) {
	if len(text) == 0 { return 0, false }
	sign := 1.0
	index := 0
	if text[0] == '-' { sign = -1; index = 1 } else if text[0] == '+' { index = 1 }
	whole: f64 = 0
	digits := 0
	for index < len(text) && text[index] >= '0' && text[index] <= '9' {
		whole = whole*10 + f64(text[index]-'0')
		index += 1
		digits += 1
	}
	if index < len(text) && text[index] == '.' {
		index += 1
		scale := f64(0.1)
		for index < len(text) && text[index] >= '0' && text[index] <= '9' {
			whole += f64(text[index]-'0')*scale
			scale *= 0.1
			index += 1
			digits += 1
		}
	}
	if digits == 0 || index != len(text) { return 0, false }
	return sign*whole, true
}

stress_target_id :: proc(s: ^Stress_State) -> string {
	return string(s.target_id[:s.target_id_len])
}

stress_target_path :: proc(s: ^Stress_State) -> string {
	return string(s.target_path[:s.target_path_len])
}

stress_target_name :: proc(s: ^Stress_State) -> string {
	return string(s.target_name[:s.target_name_len])
}

// Caliber publishes entry paths in Windows extended-length form on some
// listings while playback reports the ordinary form; compare either spelling.
stress_trim_path :: proc(path: string) -> string {
	if strings.has_prefix(path, `\\?\`) { return path[4:] }
	return path
}

stress_same_path :: proc(a, b: string) -> bool {
	return a == b || stress_trim_path(a) == stress_trim_path(b)
}

stress_settle_step :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) -> bool {
	// Wait until backend publications (late thumbnails, waveforms) have been
	// quiet for a moment, snapshot after that settle, then verify a full second
	// with no builds, uploads, or submissions.
	if !s.settle_snapshotted {
		if stress_now_ms(s.last_revision_at) >= 1500 && stress_now_ms(s.stage_started) >= 500 {
			stress_snapshot_settle(app, s, window)
			s.settle_snapshotted = true
			s.stage_started = time.now()
		}
		return false
	}
	return stress_now_ms(s.stage_started) >= 1000
}

stress_copy_bytes :: proc(destination: []u8, source: string) -> int {
	count := min(len(destination), len(source))
	copy(destination[:count], source[:count])
	return count
}

stress_copy_target :: proc(s: ^Stress_State, row: Entry) {
	s.target_id_len = stress_copy_bytes(s.target_id[:], row.id)
	s.target_path_len = stress_copy_bytes(s.target_path[:], row.path)
	s.target_name_len = stress_copy_bytes(s.target_name[:], row.name)
	s.target_index = row.index
	s.target_stale = false
	s.target_missed = false
	s.target_retried = false
	s.status_code = 0
}

stress_now_ms :: proc(since: time.Time) -> f64 {
	return f64(time.duration_nanoseconds(time.since(since)))/1_000_000.0
}

stress_elapsed_ms :: proc(s: ^Stress_State) -> f64 {
	return stress_now_ms(s.started)
}

stress_report_due :: proc(s: ^Stress_State) -> bool {
	due := stress_now_ms(s.last_report) >= f64(s.report_ms)
	if due { s.last_report = time.now() }
	return due
}

stress_next_request :: proc(app: ^App) -> u64 {
	app.next_diagnostic_request_id += 1
	return app.next_diagnostic_request_id
}

stress_send_select_row :: proc(app: ^App, id: string, index: int, audition: bool, request_id: u64) {
	send(app, Command{
		op="select",
		id=id,
		index=index,
		listing_revision=app.state.listing_revision,
		audition=audition,
		request_id=request_id,
	})
}

stress_send_select :: proc(app: ^App, row: Entry, audition: bool, request_id: u64) {
	stress_send_select_row(app, row.id, row.index, audition, request_id)
}

stress_snapshot_settle :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	stats := alicorn.frame_stats_snapshot(ui.runtime_of(window))
	s.settle_frames = stats.frames_built
	s.settle_submits = stats.gpu_submits
	s.settle_builds = app.builds
	s.settle_surface = stats.surface_updates
	s.settle_geo = stats.surface_geometry_updates
	s.settle_created = stats.nodes_created
}

stress_have_flat_idle :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) -> (flat: bool, frames_delta, submits_delta, builds_delta, surface_delta, geo_delta, created_delta: u64) {
	stats := alicorn.frame_stats_snapshot(ui.runtime_of(window))
	frames_delta = stats.frames_built-s.settle_frames
	submits_delta = stats.gpu_submits-s.settle_submits
	builds_delta = app.builds-s.settle_builds
	surface_delta = stats.surface_updates-s.settle_surface
	geo_delta = stats.surface_geometry_updates-s.settle_geo
	created_delta = stats.nodes_created-s.settle_created
	flat = frames_delta == 0 && submits_delta == 0 && builds_delta == 0 &&
		surface_delta == 0 && geo_delta == 0
	return
}

stress_counters_string :: proc(app: ^App, window: ui.Application_Context) -> string {
	stats := alicorn.frame_stats_snapshot(ui.runtime_of(window))
	return fmt.tprintf(
		"builds=%d frames=%d gpu_submits=%d surface_updates=%d geo_updates=%d nodes_created=%d nodes_retired=%d thumb_updates=%d thumb_drawn=%d geometry_uploads=%d",
		app.builds, stats.frames_built, stats.gpu_submits, stats.surface_updates,
		stats.surface_geometry_updates, stats.nodes_created, stats.nodes_retired,
		app.thumbnails.updates, len(app.thumbnails.drawn), app.waveform_view.geometry_updates,
	)
}

stress_print_progress :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context, event: string) {
	fmt.println(
		"punks_stress",
		fmt.tprintf("event=%s", event),
		fmt.tprintf("mode=%s", stress_mode_name(s.mode)),
		fmt.tprintf("elapsed_ms=%.0f", stress_elapsed_ms(s)),
		fmt.tprintf("status=%s", app.state.playback.status),
		fmt.tprintf("position=%.3f", app.state.playback.position),
		fmt.tprintf("duration=%.3f", app.state.playback.duration),
		fmt.tprintf("selected=%s", app.state.selected.name),
		stress_counters_string(app, window),
	)
}

stress_finish :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context, ok: bool, detail: string) {
	if s.finished { return }
	s.finished = true
	s.complete = ok
	fmt.println(
		"punks_stress",
		"event=complete",
		fmt.tprintf("mode=%s", stress_mode_name(s.mode)),
		fmt.tprintf("complete=%t", ok),
		fmt.tprintf("elapsed_ms=%.0f", stress_elapsed_ms(s)),
		fmt.tprintf("status=%s", app.state.playback.status),
		fmt.tprintf("position=%.3f", app.state.playback.position),
		fmt.tprintf("duration=%.3f", app.state.playback.duration),
		detail,
		stress_counters_string(app, window),
	)
	ui.quit(window)
}

stress_finish_idle :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context, ok: bool, detail: string) {
	flat, frames_delta, submits_delta, builds_delta, surface_delta, geo_delta, created_delta := stress_have_flat_idle(app, s, window)
	fmt.println(
		"punks_stress",
		"event=idle",
		fmt.tprintf("flat=%t", flat),
		fmt.tprintf("frames_delta=%d", frames_delta),
		fmt.tprintf("submits_delta=%d", submits_delta),
		fmt.tprintf("builds_delta=%d", builds_delta),
		fmt.tprintf("surface_delta=%d", surface_delta),
		fmt.tprintf("geo_delta=%d", geo_delta),
		fmt.tprintf("created_delta=%d", created_delta),
	)
	stress_finish(app, s, window, ok && flat, detail)
}

stress_fail :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context, reason: string, detail: string = "") {
	s.failure = reason
	stress_finish(app, s, window, false, fmt.tprintf("reason=%s %s", reason, detail))
}

stress_configure :: proc(app: ^App) {
	s := &app.stress
	s.mode = .None
	for arg, index in os.args {
		if strings.has_prefix(arg, "--stress=") {
			switch arg[len("--stress="):] {
			case "play", "stop": s.mode = .Play
			case "longplay": s.mode = .Play; s.continue_long = true
			case "audition": s.mode = .Audition
			case "similar": s.mode = .Similar
			case "scroll": s.mode = .Scroll
			case "zoompan": s.mode = .ZoomPan
			case "scrub": s.mode = .Scrub
			case: fmt.eprintln("Punks: --stress expects play, longplay, audition, similar, scroll, zoompan, or scrub")
			}
			if arg[len("--stress="):] == "stop" { s.seconds = 10 }
		} else if strings.has_prefix(arg, "--stress-count=") {
			s.count = stress_parse_int(arg[len("--stress-count="):], 0)
		} else if strings.has_prefix(arg, "--stress-seconds=") {
			s.seconds = stress_parse_float(arg[len("--stress-seconds="):], 0)
		} else if strings.has_prefix(arg, "--stress-report-ms=") {
			s.report_ms = stress_parse_int(arg[len("--stress-report-ms="):], 5000)
		}
		_ = index
	}
	if s.mode == .None { return }
	app.no_settings = true
	if s.report_ms <= 0 { s.report_ms = 5000 }
	switch s.mode {
	case .Play:
		if s.count <= 0 { s.count = 0 }
		// seconds == 0 means run to the natural end of the file.
	case .Audition:
		if s.count <= 0 { s.count = 1000 }
	case .Similar:
		if s.count <= 0 { s.count = 50 }
	case .Scroll:
		if s.count <= 0 { s.count = 240 }
		s.scroll_dir = 1
	case .ZoomPan:
		if s.count <= 0 { s.count = 300 }
		if s.seconds <= 0 { s.seconds = 15 }
	case .Scrub:
		if s.count <= 0 { s.count = 50 }
	case .None:
	}
}

stress_heartbeat_ms :: proc(s: ^Stress_State) -> int {
	#partial switch s.mode {
	case .Play: return 250
	case .Scrub: return 2
	case: return 10
	}
}

stress_record_latency :: proc(s: ^Stress_State, ms: f64) {
	if s.latency_count < len(s.latencies) {
		s.latencies[s.latency_count] = ms
		s.latency_count += 1
	}
}

stress_latency_summary :: proc(s: ^Stress_State) -> (p50, p95, max_ms: f64) {
	n := min(s.latency_count, len(s.latencies))
	if n == 0 { return 0, 0, 0 }
	tmp: [1024]f64
	for i in 0..<n { tmp[i] = s.latencies[i] }
	// Insertion sort: n is small (<= 1000) and this runs once per phase.
	for i in 1..<n {
		value := tmp[i]
		j := i
		for j > 0 && tmp[j-1] > value {
			tmp[j] = tmp[j-1]
			j -= 1
		}
		tmp[j] = value
	}
	p50 = tmp[min(n-1, n/2)]
	p95 = tmp[min(n-1, (n*95)/100)]
	max_ms = tmp[n-1]
	return
}

stress_arm_heartbeat :: proc(app: ^App, window: ui.Application_Context) {
	s := &app.stress
	if s.mode == .None || s.finished { return }
	delay := u64(stress_heartbeat_ms(s))*1_000_000
	_ = ui.schedule_after(window, .Frequent, delay)
}

stress_start :: proc(app: ^App, window: ui.Application_Context) {
	s := &app.stress
	if s.mode == .None { return }
	now := time.now()
	s.started = now
	s.last_report = now
	s.stage = 0
	s.stage_started = now
	s.last_revision_at = now
	stress_arm_heartbeat(app, window)
}

stress_first_file_row :: proc(app: ^App) -> (row: Entry, found: bool) {
	for entry in app.window.entries {
		if !entry.directory && len(entry.path) > 0 {
			return entry, true
		}
	}
	return {}, false
}

stress_find_file_after :: proc(app: ^App, after_index: int) -> (row: Entry, found: bool) {
	for entry in app.window.entries {
		if !entry.directory && entry.index > after_index && len(entry.path) > 0 {
			return entry, true
		}
	}
	return {}, false
}

stress_window_ready :: proc(app: ^App) -> bool {
	return app.state.ready && app.state.total > 0 && len(app.window.entries) > 0 &&
		app.window.listing_revision == app.state.listing_revision
}

stress_advance_play :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) {
			row, found := stress_first_file_row(app)
			if found {
				stress_copy_target(s, row)
				s.target_request = stress_next_request(app)
				stress_send_select(app, row, true, s.target_request)
				s.stage = 1
				s.stage_started = time.now()
			}
		}
	case 1:
		if app.state.selected.id == stress_target_id(s) && app.state.playback.status == "playing" {
			if stress_same_path(app.state.playback.file, stress_target_path(s)) {
				s.played = true
				s.play_started = time.now()
				s.last_position = app.state.playback.position
				s.last_position_at = s.play_started
				if s.continue_long && app.state.playback.duration > 121 {
					s.next_seek_at = 119.5
				}
				s.stage = 2
				stress_print_progress(app, s, window, "play_start")
			} else if !s.target_stale {
				s.target_stale = true
				fmt.println("punks_stress", "event=stale_preview", fmt.tprintf("expected=%s", stress_target_path(s)), fmt.tprintf("playing=%s", app.state.playback.file))
			}
		}
		if s.stage == 1 && stress_now_ms(s.stage_started) > 15000 {
			stress_fail(app, s, window, "play_start_timeout", fmt.tprintf("error=%s audio_error=%s", app.state.error, app.state.audio_error))
		}
	case 2:
		now := time.now()
		position := app.state.playback.position
		if position > s.last_position+0.05 {
			s.last_position = position
			s.last_position_at = now
		} else if app.state.playback.status == "playing" {
			stall := stress_now_ms(s.last_position_at)
			if stall > s.max_stall_ms { s.max_stall_ms = stall }
		}
		// Punks intentionally decodes only a bounded 120 s preview of a source
		// longer than 120 s. In longplay mode, shortly before that window ends
		// (while still playing, so transport state is preserved), use the app's
		// own scrub seek path to load the next window and keep playing through
		// the whole 30-minute file.
		if s.continue_long && !s.stop_requested && app.state.playback.status == "playing" &&
			s.next_seek_at > 0 && app.state.playback.position >= s.next_seek_at &&
			s.next_seek_at < app.state.playback.duration-1.0 && s.window_seeks < 64 {
			target_seconds := s.next_seek_at+0.75
			send(app, Command{
				op="seek",
				seconds=target_seconds,
				waveform=app.state.waveform,
				path=stress_target_path(s),
				request_id=stress_next_request(app),
			})
			s.window_seeks += 1
			s.seek_target = target_seconds
			s.seek_started = now
			s.stage = 5
			s.stage_started = now
			fmt.println("punks_stress", "event=window_seek", fmt.tprintf("seek=%d", s.window_seeks),
				fmt.tprintf("from=%.3f", app.state.playback.position), fmt.tprintf("to=%.3f", target_seconds),
				fmt.tprintf("elapsed_ms=%.0f", stress_elapsed_ms(s)))
			return
		}
		if s.seconds > 0 && !s.stop_requested && stress_now_ms(s.play_started) >= s.seconds*1000 {
			send(app, Command{op="stop"})
			s.stop_requested = true
			s.stage = 3
			s.stage_started = now
			fmt.println("punks_stress", "event=stop_sent", fmt.tprintf("position=%.3f", position),
				fmt.tprintf("elapsed_ms=%.0f", stress_now_ms(s.play_started)))
			return
		}
		if !s.stop_requested && app.state.playback.status == "idle" && stress_now_ms(s.play_started) >= 1000 {
			s.natural_end = true
			s.stage = 3
			s.stage_started = now
			if app.state.playback.duration > 0 && s.last_position < app.state.playback.duration-2 {
				s.premature_end = true
			}
			if s.last_position < 0.5 {
				s.premature_end = true
			}
			fmt.println("punks_stress", "event=playback_ended", fmt.tprintf("last_position=%.3f", s.last_position),
				fmt.tprintf("duration=%.3f", app.state.playback.duration), fmt.tprintf("premature=%t", s.premature_end))
		}
		if len(app.state.error) > 0 && app.state.error != s.last_error_shown {
			s.last_error_shown = app.state.error
			fmt.println("punks_stress", "event=backend_error", fmt.tprintf("error=%s", app.state.error))
		}
	case 3:
		if app.state.playback.status == "idle" {
			s.settle_snapshotted = false
			s.stage = 4
			s.stage_started = time.now()
		} else if stress_now_ms(s.stage_started) > 10000 {
			stress_fail(app, s, window, "stop_timeout", fmt.tprintf("status=%s", app.state.playback.status))
		}
	case 4:
		if stress_settle_step(app, s, window) {
			ok := s.played && !s.premature_end && s.max_stall_ms < 3000
			detail := fmt.tprintf(
				"played=%t natural_end=%t stopped=%t premature=%t max_stall_ms=%.0f last_position=%.3f window_seeks=%d max_gap_ms=%.0f",
				s.played, s.natural_end, s.stop_requested, s.premature_end, s.max_stall_ms, s.last_position,
				s.window_seeks, s.max_gap_ms,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	case 5:
		if app.state.playback.status == "playing" && app.state.playback.position >= s.seek_target-1.0 {
			gap := stress_now_ms(s.seek_started)
			if gap > s.max_gap_ms { s.max_gap_ms = gap }
			s.next_seek_at = s.seek_target+119.5
			s.last_position = app.state.playback.position
			s.last_position_at = time.now()
			fmt.println("punks_stress", "event=window_resume", fmt.tprintf("seek=%d", s.window_seeks),
				fmt.tprintf("position=%.3f", app.state.playback.position),
				fmt.tprintf("gap_ms=%.0f", gap), fmt.tprintf("elapsed_ms=%.0f", stress_elapsed_ms(s)))
			s.stage = 2
		} else if app.state.playback.status == "idle" && stress_now_ms(s.seek_started) > 1000 &&
			len(app.state.error) > 0 {
			stress_fail(app, s, window, "long_seek_failed", fmt.tprintf("error=%s", app.state.error))
		} else if stress_now_ms(s.seek_started) > 30000 {
			stress_fail(app, s, window, "long_seek_timeout", fmt.tprintf("status=%s error=%s", app.state.playback.status, app.state.error))
		}
	}
}

stress_send_window :: proc(app: ^App, s: ^Stress_State, offset: int) -> u64 {
	request := stress_next_request(app)
	send(app, Command{
		op="window",
		offset=offset,
		listing_revision=app.state.listing_revision,
		request_id=request,
	})
	return request
}

stress_advance_audition :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) {
			s.cursor = 0
			s.stage = 1
			s.stage_started = time.now()
		}
	case 10:
		// Waiting for the requested window page.
		if app.state.last_request_id >= s.request_id &&
			app.window.listing_revision == app.state.listing_revision &&
			app.window.offset == s.cursor && len(app.window.entries) > 0 {
			s.stage = 1
		} else if stress_now_ms(s.stage_started) > 10000 {
			stress_fail(app, s, window, "window_timeout", fmt.tprintf("cursor=%d offset=%d", s.cursor, app.window.offset))
		}
	case 1:
		if s.attempted >= s.count || s.cursor >= app.state.total {
			s.settle_snapshotted = false
			s.stage = 12
			s.stage_started = time.now()
			return
		}
		covered := app.window.listing_revision == app.state.listing_revision &&
			s.cursor >= app.window.offset && s.cursor < app.window.offset+len(app.window.entries)
		if !covered {
			s.request_id = stress_send_window(app, s, s.cursor)
			s.stage = 10
			s.stage_started = time.now()
			return
		}
		row := app.window.entries[s.cursor-app.window.offset]
		if row.directory {
			s.cursor += 1
			return
		}
		// Every 100th cycle bursts several auditions back to back so the
		// settled playback must be the final selection, never an older one.
		if !s.burst_done && s.attempted > 0 && s.attempted % 100 == 0 && s.attempted+1 < s.count {
			next_row, has_next := stress_find_file_after(app, row.index)
			if has_next {
				stress_send_select(app, row, true, stress_next_request(app))
				stress_copy_target(s, next_row)
				stress_send_select(app, next_row, true, stress_next_request(app))
				s.cursor = next_row.index+1
				s.attempted += 2
				s.burst_done = true
				s.stage = 2
				s.stage_started = time.now()
				return
			}
		}
		s.burst_done = false
		stress_copy_target(s, row)
		stress_send_select(app, row, true, stress_next_request(app))
		s.cursor = row.index+1
		s.attempted += 1
		s.stage = 2
		s.stage_started = time.now()
	case 2:
		// A background listing update can advance the backend's listing
		// revision just before a select command is dispatched. That is a
		// rejected command (the visible error says so), not a preview; refresh
		// state and retry the same row once with the current revision.
		if !s.target_retried && strings.has_prefix(app.state.error, "Stale listing revision") {
			s.target_retried = true
			_ = read_state(app)
			stress_send_select_row(app, stress_target_id(s), s.target_index, true, stress_next_request(app))
			s.stage_started = time.now()
			return
		}
		if app.state.selected.id == stress_target_id(s) {
			code := 0
			switch app.state.playback.status {
			case "loading": code = 1
			case "playing": code = 2
			case "paused": code = 3
			case "idle": code = 4
			}
			s.status_code = code
			if app.state.playback.status == "playing" {
				if stress_same_path(app.state.playback.file, stress_target_path(s)) {
					waited := stress_now_ms(s.stage_started)
					s.waits += 1
					s.wait_sum_ms += waited
					stress_record_latency(s, waited)
					if waited > s.wait_max_ms { s.wait_max_ms = waited }
					send(app, Command{op="stop"})
					s.stage = 3
					s.stage_started = time.now()
				} else if !s.target_stale {
					s.target_stale = true
					s.stale_previews += 1
					fmt.println("punks_stress", "event=stale_preview",
						fmt.tprintf("cycle=%d", s.attempted), fmt.tprintf("expected=%s", stress_target_path(s)),
						fmt.tprintf("playing=%s", app.state.playback.file))
				}
			}
		}
		if s.stage == 2 && stress_now_ms(s.stage_started) > 8000 {
			s.misses += 1
			s.target_missed = true
			fmt.println("punks_stress", "event=audition_timeout",
				fmt.tprintf("cursor=%d", s.cursor), fmt.tprintf("expected=%s", stress_target_path(s)),
				fmt.tprintf("selected=%s", app.state.selected.name), fmt.tprintf("status=%s", app.state.playback.status),
				fmt.tprintf("playing=%s", app.state.playback.file), fmt.tprintf("error=%s", app.state.error),
				fmt.tprintf("expected_id=%s", stress_target_id(s)), fmt.tprintf("selected_id=%s", app.state.selected.id),
				fmt.tprintf("target_index=%d", s.target_index), fmt.tprintf("selected_index=%d", app.state.selected_index),
				fmt.tprintf("selected_path=%s", app.state.selected.path))
			send(app, Command{op="stop"})
			s.stage = 3
			s.stage_started = time.now()
		}
	case 3:
		if app.state.playback.status == "idle" {
			if app.state.selected.id != stress_target_id(s) && !s.target_missed {
				s.mismatches += 1
				fmt.println("punks_stress", "event=selection_mismatch",
					fmt.tprintf("cycle=%d", s.attempted), fmt.tprintf("expected=%s", stress_target_id(s)),
					fmt.tprintf("selected=%s", app.state.selected.id))
			}
			s.cycles += 1
			if s.cycles % 50 == 0 {
				fmt.println("punks_stress", "event=progress", "mode=audition",
					fmt.tprintf("cycle=%d", s.cycles), fmt.tprintf("attempted=%d", s.attempted),
					fmt.tprintf("waits=%d", s.waits), fmt.tprintf("misses=%d", s.misses),
					fmt.tprintf("stale=%d", s.stale_previews), fmt.tprintf("mismatches=%d", s.mismatches),
					fmt.tprintf("max_wait_ms=%.1f", s.wait_max_ms),
					fmt.tprintf("elapsed_ms=%.0f", stress_elapsed_ms(s)),
					stress_counters_string(app, window))
			}
			s.stage = 1
		} else if stress_now_ms(s.stage_started) > 5000 {
			s.misses += 1
			s.stage = 1
		}
	case 12:
		if stress_settle_step(app, s, window) {
			ok := s.misses == 0 && s.stale_previews == 0 && s.mismatches == 0 && s.waits > 0
			avg := s.wait_sum_ms/f64(s.waits) if s.waits > 0 else 0.0
			p50, p95, max_ms := stress_latency_summary(s)
			detail := fmt.tprintf(
				"attempted=%d cycles=%d waits=%d misses=%d stale_previews=%d mismatches=%d avg_wait_ms=%.1f p50_ms=%.1f p95_ms=%.1f max_wait_ms=%.1f sample_max_ms=%.1f",
				s.attempted, s.cycles, s.waits, s.misses, s.stale_previews, s.mismatches, avg, p50, p95, s.wait_max_ms, max_ms,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	}
}

stress_part_name :: proc(index: int) -> string {
	switch index % 3 {
	case 0: return "all"
	case 1: return "attack"
	case: return "tail"
	}
}

stress_advance_similar :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) {
			row, found := stress_first_file_row(app)
			if found {
				stress_copy_target(s, row)
				s.target_request = stress_next_request(app)
				stress_send_select(app, row, false, s.target_request)
				s.stage = 1
				s.stage_started = time.now()
			}
		}
	case 1:
		if app.state.selected.id == stress_target_id(s) {
			s.stage = 2
		} else if stress_now_ms(s.stage_started) > 10000 {
			stress_fail(app, s, window, "select_timeout", fmt.tprintf("selected=%s error=%s", app.state.selected.name, app.state.error))
		}
	case 2:
		part := stress_part_name(s.search_part)
		s.target_request = stress_next_request(app)
		send(app, Command{op="find_similar", path=stress_target_path(s), part=part, request_id=s.target_request})
		s.search_started = time.now()
		s.stage = 3
		s.stage_started = time.now()
	case 3:
		if app.state.last_request_id >= s.target_request && app.state.similar.status == "ready" && app.state.similar.listed &&
			app.state.similar.part == stress_part_name(s.search_part) {
			ms := stress_now_ms(s.search_started)
			s.search_sum_ms += ms
			if ms > s.search_max_ms { s.search_max_ms = ms }
			s.search_index += 1
			fmt.println("punks_stress", "event=similar", fmt.tprintf("index=%d", s.search_index),
				fmt.tprintf("part=%s", stress_part_name(s.search_part)), fmt.tprintf("ms=%.1f", ms),
				fmt.tprintf("total=%d", app.state.total),
				stress_counters_string(app, window))
			s.search_part += 1
			if s.search_index >= s.count {
				s.target_request = stress_next_request(app)
				send(app, Command{op="close_similar", request_id=s.target_request})
				s.stage = 5
				s.stage_started = time.now()
			} else {
				s.stage = 2
			}
			return
		}
		if app.state.similar.status == "not_indexed" && !s.index_sent {
			s.index_sent = true
			s.index_request = stress_next_request(app)
			send(app, Command{op="index_sounds", request_id=s.index_request})
			s.stage = 4
			s.stage_started = time.now()
			return
		}
		if app.state.similar.status == "failed" {
			stress_fail(app, s, window, "similar_failed", fmt.tprintf("message=%s error=%s", app.state.similar.message, app.state.error))
			return
		}
		if stress_now_ms(s.stage_started) > 30000 {
			stress_fail(app, s, window, "similar_timeout",
				fmt.tprintf("status=%s listed=%t part=%s last_request=%d want=%d",
					app.state.similar.status, app.state.similar.listed, app.state.similar.part,
					app.state.last_request_id, s.target_request))
		}
	case 4:
		if app.state.last_request_id >= s.index_request && !app.state.indexing.active &&
			app.state.indexing.report.sounds > 0 {
			s.stage = 2
		} else if stress_now_ms(s.stage_started) > 120000 {
			stress_fail(app, s, window, "index_timeout",
				fmt.tprintf("active=%t sounds=%d error=%s", app.state.indexing.active, app.state.indexing.report.sounds, app.state.error))
		}
	case 5:
		if app.state.last_request_id >= s.target_request && !app.state.similar.listed {
			s.settle_snapshotted = false
			s.stage = 6
			s.stage_started = time.now()
		} else if stress_now_ms(s.stage_started) > 10000 {
			stress_fail(app, s, window, "close_similar_timeout")
		}
	case 6:
		if stress_settle_step(app, s, window) {
			avg := s.search_sum_ms/f64(s.search_index) if s.search_index > 0 else 0.0
			ok := s.search_index >= s.count
			detail := fmt.tprintf(
				"searches=%d avg_ms=%.1f max_ms=%.1f", s.search_index, avg, s.search_max_ms,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	}
}

stress_advance_scroll :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) && app.list_node != 0 {
			s.stage = 1
			s.stage_started = time.now()
		}
	case 1:
		// Let the first window's thumbnails arrive before scrolling.
		if stress_now_ms(s.stage_started) >= 800 {
			s.stage = 2
			s.scroll_row = 0
			s.scroll_dir = 1
			s.scroll_thumb_max = len(app.thumbnails.drawn)
		}
	case 2:
		if s.scroll_step >= s.count {
			s.settle_snapshotted = false
			s.stage = 4
			s.stage_started = time.now()
			return
		}
		rt := ui.runtime_of(window)
		limit := max(1, app.state.total-8)
		if s.scroll_row < 0 { s.scroll_row = 0; s.scroll_dir = 1 }
		if s.scroll_row > limit { s.scroll_row = limit; s.scroll_dir = -1 }
		_ = alicorn.scroll_region_set_offset(rt, app.list_node, f32(s.scroll_row*ROW_HEIGHT))
		s.scroll_prev_builds = app.builds
		s.scroll_prev_window_rev = app.window.listing_revision*1_000_000 + u64(max(0, app.window.offset))
		ui.invalidate(window, "stress scroll")
		s.stage_started = time.now()
		s.stage = 3
	case 3:
		if app.builds > s.scroll_prev_builds {
			ms := stress_now_ms(s.stage_started)
			s.scroll_sum_ms += ms
			if ms > s.scroll_max_ms { s.scroll_max_ms = ms }
			drawn := len(app.thumbnails.drawn)
			if drawn > s.scroll_thumb_max { s.scroll_thumb_max = drawn }
			s.scroll_step += 1
			s.scroll_row += 4*s.scroll_dir
			if s.scroll_step % 25 == 0 {
				fmt.println("punks_stress", "event=progress", "mode=scroll",
					fmt.tprintf("step=%d", s.scroll_step), fmt.tprintf("row=%d", s.scroll_row),
					fmt.tprintf("window_offset=%d", app.window.offset), fmt.tprintf("window_rows=%d", len(app.window.entries)),
					fmt.tprintf("max_frame_ms=%.1f", s.scroll_max_ms),
					fmt.tprintf("thumb_max_drawn=%d", s.scroll_thumb_max),
					stress_counters_string(app, window))
			}
			s.stage = 2
		} else if stress_now_ms(s.stage_started) > 3000 {
			s.stage = 2
		}
	case 4:
		if stress_settle_step(app, s, window) {
			avg := s.scroll_sum_ms/f64(s.scroll_step) if s.scroll_step > 0 else 0.0
			// The app clears the thumbnail upload cache once it exceeds 512
			// entries, so one frame can transiently hold 512 plus that frame's
			// visible rows. Anything below 1024 is bounded.
			ok := s.scroll_step >= s.count && s.scroll_thumb_max < 1024
			detail := fmt.tprintf(
				"steps=%d avg_frame_ms=%.1f max_frame_ms=%.1f thumb_max_drawn=%d",
				s.scroll_step, avg, s.scroll_max_ms, s.scroll_thumb_max,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	}
}

stress_advance_zoompan :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) {
			row, found := stress_first_file_row(app)
			if found {
				stress_copy_target(s, row)
				stress_send_select(app, row, true, stress_next_request(app))
				s.stage = 1
				s.stage_started = time.now()
			}
		}
	case 1:
		if app.state.selected.id == stress_target_id(s) && app.state.playback.status == "playing" &&
			stress_same_path(app.state.playback.file, stress_target_path(s)) && waveform_ready(app) {
			s.play_started = time.now()
			s.zp_start_position = app.state.playback.position
			s.zp_last_position = s.zp_start_position
			s.zp_geo_updates = app.waveform_view.geometry_updates
			s.stage = 2
			stress_print_progress(app, s, window, "zoompan_start")
		} else if stress_now_ms(s.stage_started) > 15000 {
			stress_fail(app, s, window, "zoompan_start_timeout", fmt.tprintf("status=%s error=%s", app.state.playback.status, app.state.error))
		}
	case 2:
		if s.zp_step >= s.count || stress_now_ms(s.play_started) >= s.seconds*1000 {
			s.zp_last_position = app.state.playback.position
			send(app, Command{op="stop"})
			s.stage = 5
			s.stage_started = time.now()
			return
		}
		levels := [8]f32{1.0, 1.5, 2.0, 4.0, 8.0, 16.0, 6.0, 2.5}
		anchors := [4]f32{0.02, 0.1, 0.02, 0.25}
		zoom := levels[s.zp_step%len(levels)]
		anchor := anchors[(s.zp_step/2)%len(anchors)]
		waveform_zoom_to(app, zoom, anchor)
		pan := f32(0.02) if (s.zp_step%2) == 0 else f32(-0.02)
		waveform_pan_by(app, pan)
		ui.invalidate(window, "stress zoompan")
		s.zp_prev_builds = app.builds
		s.stage_started = time.now()
		s.stage = 3
	case 3:
		if app.builds > s.zp_prev_builds {
			ms := stress_now_ms(s.stage_started)
			s.zp_sum_ms += ms
			if ms > s.zp_max_ms { s.zp_max_ms = ms }
			if waveform_ready(app) {
				expected := waveform_fraction(app)
				drawn := app.waveform_view.head_fraction
				if app.waveform_view.head_visible && expected >= 0 && expected <= 1 {
					error := abs(drawn-expected)
					if error > s.zp_max_head_err { s.zp_max_head_err = error }
					s.zp_checks += 1
				}
			}
			s.zp_last_position = app.state.playback.position
			s.zp_step += 1
			if s.zp_step % 25 == 0 {
				fmt.println("punks_stress", "event=progress", "mode=zoompan",
					fmt.tprintf("step=%d", s.zp_step), fmt.tprintf("zoom=%.2f", waveform_zoom_level(&app.waveform_view)),
					fmt.tprintf("position=%.3f", app.state.playback.position),
					fmt.tprintf("head_err=%.5f", s.zp_max_head_err),
					fmt.tprintf("max_frame_ms=%.1f", s.zp_max_ms),
					stress_counters_string(app, window))
			}
			s.stage = 2
		} else if stress_now_ms(s.stage_started) > 3000 {
			s.stage = 2
		}
	case 5:
		if app.state.playback.status == "idle" {
			s.settle_snapshotted = false
			s.stage = 6
			s.stage_started = time.now()
		} else if stress_now_ms(s.stage_started) > 10000 {
			stress_fail(app, s, window, "zoompan_stop_timeout")
		}
	case 6:
		if stress_settle_step(app, s, window) {
			stats := alicorn.frame_stats_snapshot(ui.runtime_of(window))
			avg := s.zp_sum_ms/f64(s.zp_step) if s.zp_step > 0 else 0.0
			advanced := s.zp_last_position-s.zp_start_position
			uploaded := stats.surface_geometry_updates
			ok := s.zp_step >= 10 && s.zp_checks > 0 && s.zp_max_head_err < 0.02 && stats.gpu_submits > 0
			detail := fmt.tprintf(
				"steps=%d avg_frame_ms=%.1f max_frame_ms=%.1f checks=%d max_head_err=%.5f advanced=%.3f geom_updates_seen=%d",
				s.zp_step, avg, s.zp_max_ms, s.zp_checks, s.zp_max_head_err, advanced, uploaded,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	}
}

stress_advance_scrub :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	switch s.stage {
	case 0:
		if stress_window_ready(app) {
			row, found := stress_first_file_row(app)
			if found {
				stress_copy_target(s, row)
				s.target_request = stress_next_request(app)
				stress_send_select(app, row, true, s.target_request)
				s.stage = 1
				s.stage_started = time.now()
			}
		}
	case 1:
		if app.state.selected.id == stress_target_id(s) && app.state.playback.status == "playing" &&
			stress_same_path(app.state.playback.file, stress_target_path(s)) {
			s.played = true
			s.scrub_step = 0
			s.latency_count = 0
			s.play_started = time.now()
			s.stage = 10
			s.stage_started = time.now()
			stress_print_progress(app, s, window, "scrub_start")
		} else if stress_now_ms(s.stage_started) > 15000 {
			stress_fail(app, s, window, "scrub_play_timeout", fmt.tprintf("status=%s error=%s", app.state.playback.status, app.state.error))
		}
	case 10:
		// Let the look-ahead ring fill so the in-window phase really seeks
		// inside decoded audio. --stress-seconds overrides the settle wait.
		wait_ms := s.seconds*1000 if s.seconds > 0 else 1200
		if stress_now_ms(s.play_started) >= wait_ms {
			s.stage = 2
			s.stage_started = time.now()
		}
	case 2:
		if s.scrub_step >= 100 {
			p50, p95, mx := stress_latency_summary(s)
			s.in_p50_ms = p50
			s.in_p95_ms = p95
			s.in_max_ms = mx
			s.latency_count = 0
			s.scrub_step = 0
			s.stage = 3
			return
		}
		// Seek ahead inside the decoded look-ahead ring. A 120 s ring holds the
		// window from the playhead forward, so repeated in-window seeks walk
		// forward within it rather than jumping back over overwritten history.
		target := app.state.playback.position+2.0
		if app.state.playback.duration > 2 && target > app.state.playback.duration-2 {
			target = app.state.playback.duration-2
		}
		s.scrub_target = target
		send(app, Command{
			op="seek",
			seconds=target,
			waveform=app.state.waveform,
			path=stress_target_path(s),
			request_id=stress_next_request(app),
		})
		s.stage_started = time.now()
		s.stage = 20
	case 20:
		if app.state.playback.status == "playing" &&
			abs(app.state.playback.position-s.scrub_target) < 0.5 {
			stress_record_latency(s, stress_now_ms(s.stage_started))
			s.scrub_step += 1
			s.stage = 2
		} else if stress_now_ms(s.stage_started) > 2000 {
			s.scrub_errors += 1
			stress_record_latency(s, stress_now_ms(s.stage_started))
			s.scrub_step += 1
			s.stage = 2
		}
	case 3:
		if s.scrub_step >= s.count {
			p50, p95, mx := stress_latency_summary(s)
			s.out_p50_ms = p50
			s.out_p95_ms = p95
			s.out_max_ms = mx
			s.latency_count = 0
			s.scrub_step = 0
			s.stage = 4
			return
		}
		half := s.scrub_step/2
		target := f64(500+(half%10)*17)
		if s.scrub_step%2 != 0 {
			target = 1400.0+f64((half%10)*17)
		}
		if app.state.playback.duration > 2 && target > app.state.playback.duration-2 {
			target = app.state.playback.duration-2
		}
		s.scrub_target = target
		send(app, Command{
			op="seek",
			seconds=target,
			waveform=app.state.waveform,
			path=stress_target_path(s),
			request_id=stress_next_request(app),
		})
		s.stage_started = time.now()
		s.stage = 21
	case 21:
		if app.state.playback.status == "playing" &&
			abs(app.state.playback.position-s.scrub_target) < 0.5 {
			stress_record_latency(s, stress_now_ms(s.stage_started))
			s.scrub_step += 1
			s.stage = 3
		} else if stress_now_ms(s.stage_started) > 5000 {
			s.scrub_errors += 1
			stress_record_latency(s, stress_now_ms(s.stage_started))
			s.scrub_step += 1
			s.stage = 3
		}
	case 4:
		final_target: f64 = 0
		for i in 0..<24 {
			t := 60.0+f64((i*73)%1600)
			if app.state.playback.duration > 2 && t > app.state.playback.duration-2 {
				t = app.state.playback.duration-2
			}
			final_target = t
			send(app, Command{
				op="seek",
				seconds=t,
				waveform=app.state.waveform,
				path=stress_target_path(s),
				request_id=stress_next_request(app),
			})
		}
		s.scrub_last_target = final_target
		s.stage_started = time.now()
		s.stage = 22
	case 22:
		if app.state.playback.status == "playing" &&
			abs(app.state.playback.position-s.scrub_last_target) < 0.5 {
			s.scrub_settle_ms = stress_now_ms(s.stage_started)
			s.scrub_latest_ok = true
			s.stage = 5
			s.stage_started = time.now()
		} else if stress_now_ms(s.stage_started) > 5000 {
			s.scrub_settle_ms = stress_now_ms(s.stage_started)
			s.scrub_latest_ok = false
			s.scrub_errors += 1
			s.stage = 5
			s.stage_started = time.now()
		}
	case 5:
		send(app, Command{op="stop"})
		s.stage = 6
		s.stage_started = time.now()
	case 6:
		if app.state.playback.status == "idle" {
			s.settle_snapshotted = false
			s.stage = 7
			s.stage_started = time.now()
		} else if stress_now_ms(s.stage_started) > 5000 {
			stress_fail(app, s, window, "scrub_stop_timeout", fmt.tprintf("status=%s", app.state.playback.status))
		}
	case 7:
		if stress_settle_step(app, s, window) {
			ok := s.played && s.in_p95_ms < 20.0 && s.out_p95_ms < 100.0 && s.scrub_latest_ok && s.scrub_errors == 0
			detail := fmt.tprintf(
				"in_n=100 in_p50_ms=%.2f in_p95_ms=%.2f in_max_ms=%.2f out_n=%d out_p50_ms=%.2f out_p95_ms=%.2f out_max_ms=%.2f scrub_settle_ms=%.1f scrub_last=%.1f scrub_latest_ok=%t scrub_errors=%d",
				s.in_p50_ms, s.in_p95_ms, s.in_max_ms, s.count, s.out_p50_ms, s.out_p95_ms, s.out_max_ms,
				s.scrub_settle_ms, s.scrub_last_target, s.scrub_latest_ok, s.scrub_errors,
			)
			stress_finish_idle(app, s, window, ok, detail)
		}
	}
}

stress_advance :: proc(app: ^App, s: ^Stress_State, window: ui.Application_Context) {
	if s.finished || s.mode == .None { return }
	if app.revision != s.seen_revision {
		s.seen_revision = app.revision
		s.last_revision_at = time.now()
		ui.invalidate(window, "stress backend state changed")
	}
	// Overall safety deadline. Playback allows a slow first load, then measures
	// its own run from the moment playback actually started.
	if s.mode == .Play {
		if !s.played {
			if stress_elapsed_ms(s) > 180000 {
				stress_fail(app, s, window, "load_timeout", "")
				return
			}
		} else {
			limit_ms := s.seconds*1000+60000 if s.seconds > 0 else 2100e3
			if stress_now_ms(s.play_started) > limit_ms {
				stress_fail(app, s, window, "timeout", "")
				return
			}
		}
	} else if stress_elapsed_ms(s) > 3600e3 {
		stress_fail(app, s, window, "timeout", "")
		return
	}

	if stress_report_due(s) && s.stage > 0 {
		stress_print_progress(app, s, window, "progress")
	}

	switch s.mode {
	case .Play: stress_advance_play(app, s, window)
	case .Audition: stress_advance_audition(app, s, window)
	case .Similar: stress_advance_similar(app, s, window)
	case .Scroll: stress_advance_scroll(app, s, window)
	case .ZoomPan: stress_advance_zoompan(app, s, window)
	case .Scrub: stress_advance_scrub(app, s, window)
	case .None:
	}
}

stress_on_wake :: proc(app: ^App, window: ui.Application_Context) {
	if app.stress.mode == .None || app.stress.finished { return }
	stress_advance(app, &app.stress, window)
}

stress_on_scheduled :: proc(app: ^App, window: ui.Application_Context, class: ui.Scheduled_Wake_Class) {
	if class != .Frequent || app.stress.mode == .None { return }
	if !app.stress.finished {
		_ = read_state(app)
		stress_advance(app, &app.stress, window)
	}
	stress_arm_heartbeat(app, window)
}
