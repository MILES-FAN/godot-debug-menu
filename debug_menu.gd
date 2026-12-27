extends CanvasLayer

## Emitted whenever `style` changes.
signal style_changed(new_style: int)

@export var fps: Label
@export var frame_time: Label
@export var frame_number: Label
@export var frame_history_total_avg: Label
@export var frame_history_total_min: Label
@export var frame_history_total_max: Label
@export var frame_history_total_last: Label
@export var frame_history_cpu_avg: Label
@export var frame_history_cpu_min: Label
@export var frame_history_cpu_max: Label
@export var frame_history_cpu_last: Label
@export var frame_history_gpu_avg: Label
@export var frame_history_gpu_min: Label
@export var frame_history_gpu_max: Label
@export var frame_history_gpu_last: Label
@export var fps_graph: Panel
@export var total_graph: Panel
@export var cpu_graph: Panel
@export var gpu_graph: Panel
@export var gpu_header: Label
@export var gpu_graph_title: Label
@export var pacing_summary: Label
@export var pacing_graph: Control
@export var information: Label
@export var settings: Label

## Show the Digital Foundry-style frame pacing graph in detailed modes.
@export var show_frame_pacing := true

## Interval in seconds between GPU sync probes when native GPU timestamps are unavailable (e.g., Metal).
@export var gpu_sync_interval_sec := 1.0

## The number of frames to keep in history for graph drawing and best/worst calculations.
## Currently, this also affects how FPS is measured.
const HISTORY_NUM_FRAMES = 150

const GRAPH_SIZE = Vector2(150, 25)
const GRAPH_MIN_FPS = 10
const GRAPH_MAX_FPS = 160
const GRAPH_MIN_FRAMETIME = 1.0 / GRAPH_MIN_FPS
const GRAPH_MAX_FRAMETIME = 1.0 / GRAPH_MAX_FPS

const GPU_BLIND_LIMIT = 15
const PACING_HISTORY_FRAMES = 180
const PACING_MAX_MS = 50.0
const PACING_GUIDE_60_MS = 1000.0 / 60.0
const PACING_GUIDE_30_MS = 1000.0 / 30.0
const PACING_SUMMARY_INTERVAL_SEC = 0.25
const PACING_LABEL_WIDTH = 30.0

const UNAVAILABLE_COLOR = Color(0.75, 0.78, 0.85, 0.85)
const PACING_WAVE_COLOR = Color.from_rgba8(56, 224, 248)
const PACING_BG_COLOR = Color(0.0, 0.0, 0.0, 0.38)
const PACING_BORDER_COLOR = Color(1.0, 1.0, 1.0, 0.85)
const PACING_CENTER_COLOR = Color(1.0, 1.0, 1.0, 0.30)
const PACING_GUIDE_60_COLOR = Color(0.45, 0.90, 0.55, 0.38)
const PACING_GUIDE_30_COLOR = Color(1.0, 0.78, 0.32, 0.38)

## Debug menu display style.
enum Style {
	HIDDEN,  ## Debug menu is hidden.
	VISIBLE_COMPACT,  ## Debug menu is visible, with only the FPS, FPS cap (if any) and time taken to render the last frame.
	VISIBLE_DETAILED,  ## Debug menu is visible with full information, including graphs and frame pacing.
	MAX,  ## Represents the size of the built-in Style enum.
}

## GPU render-time measurement mode.
enum GpuMode {
	PENDING,      ## Waiting for the first valid GPU timestamp sample.
	NATIVE,       ## Engine `viewport_get_measured_render_time_gpu()` is available (Vulkan / D3D12).
	ESTIMATED,    ## Engine timestamps unavailable (e.g., Metal); using low-frequency GPU sync probes.
	UNAVAILABLE,  ## Headless mode or no RenderingDevice available.
}

## Optional extra display styles appended after `Style.VISIBLE_DETAILED` by host projects.
var extra_style_count := 0
## Optional callback `func() -> String` that overrides the settings label text.
var custom_settings_provider: Callable = Callable()
## Optional callback `func() -> bool`; when it returns true, GPU sync probing is skipped for that frame.
var gpu_sync_suppressed: Callable = Callable()
## Set true while running temporary host diagnostics to avoid polluting the frame pacing buffer.
var pause_pacing_recording := false
## Text shown for unavailable/pending numeric metrics.
var unavailable_text := "N/A":
	set(value):
		unavailable_text = value
		_gpu_labels_dirty = true
## Label text for the GPU table row when using sync estimation.
var gpu_estimated_header := "GPU (est):":
	set(value):
		gpu_estimated_header = value
		_apply_gpu_mode_labels()
## Label text for the GPU graph title when using sync estimation.
var gpu_estimated_graph_title := "GPU (est): ":
	set(value):
		gpu_estimated_graph_title = value
		_apply_gpu_mode_labels()

## The style to use when drawing the debug menu.
## Accepts built-in `Style` values as well as host-extended indices `[Style.MAX, Style.MAX + extra_style_count)`.
var style: int = Style.HIDDEN:
	set(value):
		var prev := style
		style = value
		var show_any := style != Style.HIDDEN
		visible = show_any
		if show_any:
			var detailed := style >= Style.VISIBLE_DETAILED
			frame_number.visible = detailed
			$DebugMenu/VBoxContainer/FrameTimeHistory.visible = detailed
			$DebugMenu/VBoxContainer/FPSGraph.visible = detailed
			$DebugMenu/VBoxContainer/TotalGraph.visible = detailed
			$DebugMenu/VBoxContainer/CPUGraph.visible = detailed
			$DebugMenu/VBoxContainer/GPUGraph.visible = detailed
			if pacing_summary != null:
				pacing_summary.visible = detailed and show_frame_pacing
			if pacing_graph != null:
				pacing_graph.visible = detailed and show_frame_pacing
			information.visible = detailed
			settings.visible = detailed
			if detailed and prev != style:
				ensure_gpu_measurement()
				update_settings_label()
		if prev != style:
			style_changed.emit(style)

# Value of `Time.get_ticks_usec()` on the previous frame.
var last_tick := 0

var thread := Thread.new()

## Returns the sum of all values of an array (use as a parameter to `Array.reduce()`).
var sum_func := func avg(accum: float, number: float) -> float: return accum + number

# History of the last `HISTORY_NUM_FRAMES` rendered frames.
var frame_history_total: Array[float] = []
var frame_history_cpu: Array[float] = []
var frame_history_gpu: Array[float] = []
var fps_history: Array[float] = []  # Only used for graphs.

var frametime_avg := GRAPH_MIN_FRAMETIME
var frametime_cpu_avg := GRAPH_MAX_FRAMETIME
var frametime_gpu_avg := GRAPH_MIN_FRAMETIME
var frames_per_second := float(GRAPH_MIN_FPS)
var frame_time_gradient := Gradient.new()

var _is_headless := false
var _has_rd := false
var _gpu_mode := GpuMode.PENDING
var _gpu_blind_frames := 0
var _has_gpu_sample := false
var _last_gpu_ms := 0.0
var _gpu_sync_elapsed := 0.0
var _gpu_sync_probing := false
var _gpu_sync_buf := RID()
var _gpu_labels_dirty := true
var _last_settings_text := ""

# Frame pacing ring buffer (O(1) per-frame writes, no per-frame allocation).
var _pacing_ring := PackedFloat32Array()
var _pacing_head := 0
var _pacing_count := 0
var _pacing_ordered := PackedFloat32Array()
var _pacing_summary_timer := 0.0
var _last_pacing_text := ""


func _init() -> void:
	# This must be done here instead of `_ready()` to avoid having `visibility_changed` be emitted immediately.
	visible = false

	if not InputMap.has_action("cycle_debug_menu"):
		# Create default input action if no user-defined override exists.
		# We can't do it in the editor plugin's activation code as it doesn't seem to work there.
		InputMap.add_action("cycle_debug_menu")
		var event := InputEventKey.new()
		event.keycode = KEY_F3
		InputMap.action_add_event("cycle_debug_menu", event)


func _ready() -> void:
	fps_graph.draw.connect(_fps_graph_draw)
	total_graph.draw.connect(_total_graph_draw)
	cpu_graph.draw.connect(_cpu_graph_draw)
	gpu_graph.draw.connect(_gpu_graph_draw)
	if pacing_graph != null:
		pacing_graph.draw.connect(_pacing_graph_draw)

	fps_history.resize(HISTORY_NUM_FRAMES)
	frame_history_total.resize(HISTORY_NUM_FRAMES)
	frame_history_cpu.resize(HISTORY_NUM_FRAMES)
	frame_history_gpu.resize(HISTORY_NUM_FRAMES)
	_pacing_ring.resize(PACING_HISTORY_FRAMES)
	_pacing_ring.fill(0.0)

	# NOTE: Both FPS and frametimes are colored following FPS logic
	# (red = 10 FPS, yellow = 60 FPS, green = 110 FPS, cyan = 160 FPS).
	# This makes the color gradient non-linear.
	# Colors are taken from <https://tailwindcolor.com/>.
	frame_time_gradient.set_color(0, Color.from_rgba8(239, 68, 68))   # red-500
	frame_time_gradient.set_color(1, Color.from_rgba8(56, 189, 248))  # light-blue-400
	frame_time_gradient.add_point(0.3333, Color.from_rgba8(250, 204, 21))  # yellow-400
	frame_time_gradient.add_point(0.6667, Color.from_rgba8(128, 226, 95))  # 50-50 mix of lime-400 and green-400

	_is_headless = DisplayServer.get_name() == "headless"
	_has_rd = RenderingServer.get_rendering_device() != null
	if _is_headless or not _has_rd:
		_gpu_mode = GpuMode.UNAVAILABLE

	get_viewport().size_changed.connect(update_settings_label)

	# Display loading text while information is being queried,
	# in case the user toggles the full debug menu just after starting the project.
	information.text = "Loading hardware information...\n\n "
	settings.text = "Loading project information..."
	_apply_gpu_mode_labels()
	_refresh_gpu_cells()

	# Skip hardware driver thread in headless environments (CI / automated tests) where GPU queries may hang.
	if _is_headless:
		update_settings_label()
		return

	# Keep all scene-tree/Label mutations on the main thread; only the slow driver query runs in the worker thread.
	ensure_gpu_measurement()
	update_settings_label()
	thread.start(update_information_label)


func _input(event: InputEvent) -> void:
	# Exact match prevents modified combos (e.g. Shift+F3) from cycling the menu.
	if event.is_action_pressed("cycle_debug_menu", false, true):
		var total_styles := Style.MAX + maxi(extra_style_count, 0)
		style = wrapi(style + 1, 0, total_styles)


func _exit_tree() -> void:
	if _gpu_sync_buf.is_valid():
		var rd := RenderingServer.get_rendering_device()
		if rd != null:
			rd.free_rid(_gpu_sync_buf)
		_gpu_sync_buf = RID()
	if thread.is_started():
		thread.wait_to_finish()


## Re-enable viewport render-time measurement on the root viewport (safe no-op in headless mode).
func ensure_gpu_measurement() -> void:
	if _is_headless:
		return
	var vp := get_viewport()
	if vp != null:
		RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)


## Current GPU render-time measurement mode.
func get_gpu_mode() -> GpuMode:
	return _gpu_mode


## Whether at least one valid GPU render-time sample has been recorded.
func has_gpu_sample() -> bool:
	return _has_gpu_sample


## Chronological copy of the recorded frame pacing samples (milliseconds).
func get_pacing_samples() -> PackedFloat32Array:
	return _ordered_pacing_samples().duplicate()


## Update hardware/rendering settings label (this can change at runtime based on window
## size and graphics settings). Automatically called when the window is resized.
## To update when graphics settings are changed, call `DebugMenu.update_settings_label()`.
func update_settings_label() -> void:
	var new_text := ""
	if custom_settings_provider.is_valid():
		new_text = str(custom_settings_provider.call())
	else:
		new_text = _build_default_settings_text()
	if new_text != _last_settings_text:
		_last_settings_text = new_text
		settings.text = new_text


func _build_default_settings_text() -> String:
	var out := ""
	if ProjectSettings.has_setting("application/config/version"):
		out += "Project Version: %s\n" % ProjectSettings.get_setting("application/config/version")

	var rendering_method := str(ProjectSettings.get_setting_with_override("rendering/renderer/rendering_method"))
	var rendering_method_string := rendering_method
	match rendering_method:
		"forward_plus":
			rendering_method_string = "Forward+"
		"mobile":
			rendering_method_string = "Forward Mobile"
		"gl_compatibility":
			rendering_method_string = "Compatibility"
	out += "Rendering Method: %s\n" % rendering_method_string

	var viewport := get_viewport()
	if viewport == null:
		return out

	# The size of the viewport rendering, which determines which resolution 3D is rendered at.
	var viewport_render_size := Vector2i()
	if viewport.content_scale_mode == Window.CONTENT_SCALE_MODE_VIEWPORT:
		viewport_render_size = viewport.get_visible_rect().size
		out += "Viewport: %d×%d, Window: %d×%d\n" % [viewport.get_visible_rect().size.x, viewport.get_visible_rect().size.y, viewport.size.x, viewport.size.y]
	else:
		viewport_render_size = viewport.size
		out += "Viewport: %d×%d\n" % [viewport.size.x, viewport.size.y]

	if viewport.get_camera_3d():
		var scaling_3d_mode_string := "(unknown)"
		match viewport.scaling_3d_mode:
			Viewport.SCALING_3D_MODE_BILINEAR:
				scaling_3d_mode_string = "Bilinear"
			Viewport.SCALING_3D_MODE_FSR:
				scaling_3d_mode_string = "FSR 1.0"
			Viewport.SCALING_3D_MODE_FSR2:
				scaling_3d_mode_string = "FSR 2.2"
			Viewport.SCALING_3D_MODE_METALFX_SPATIAL:
				scaling_3d_mode_string = "MetalFX Spatial"
			Viewport.SCALING_3D_MODE_METALFX_TEMPORAL:
				scaling_3d_mode_string = "MetalFX Temporal"

		var antialiasing_3d_string := ""
		if viewport.scaling_3d_mode == Viewport.SCALING_3D_MODE_FSR2:
			antialiasing_3d_string += (" + " if not antialiasing_3d_string.is_empty() else "") + "FSR 2.2"
		elif viewport.scaling_3d_mode == Viewport.SCALING_3D_MODE_METALFX_TEMPORAL:
			antialiasing_3d_string += (" + " if not antialiasing_3d_string.is_empty() else "") + "MetalFX Temporal"
		elif viewport.use_taa:
			antialiasing_3d_string += (" + " if not antialiasing_3d_string.is_empty() else "") + "TAA"
		if viewport.msaa_3d >= Viewport.MSAA_2X:
			antialiasing_3d_string += (" + " if not antialiasing_3d_string.is_empty() else "") + "%d× MSAA" % pow(2, viewport.msaa_3d)
		if viewport.screen_space_aa == Viewport.SCREEN_SPACE_AA_FXAA:
			antialiasing_3d_string += (" + " if not antialiasing_3d_string.is_empty() else "") + "FXAA"

		out += "3D scale (%s): %d%% = %d×%d" % [
				scaling_3d_mode_string,
				viewport.scaling_3d_scale * 100,
				viewport_render_size.x * viewport.scaling_3d_scale,
				viewport_render_size.y * viewport.scaling_3d_scale,
		]

		if not antialiasing_3d_string.is_empty():
			out += "\n3D Antialiasing: %s" % antialiasing_3d_string

		var environment := viewport.get_camera_3d().get_world_3d().environment
		if environment:
			if environment.ssr_enabled:
				out += "\nSSR: %d Steps" % environment.ssr_max_steps
			if environment.ssao_enabled:
				out += "\nSSAO: On"
			if environment.ssil_enabled:
				out += "\nSSIL: On"
			if environment.sdfgi_enabled:
				out += "\nSDFGI: %d Cascades" % environment.sdfgi_cascades
			if environment.glow_enabled:
				out += "\nGlow: On"
			if environment.volumetric_fog_enabled:
				out += "\nVolumetric Fog: On"

	var antialiasing_2d_string := ""
	if viewport.msaa_2d >= Viewport.MSAA_2X:
		antialiasing_2d_string = "%d× MSAA" % pow(2, viewport.msaa_2d)
	if not antialiasing_2d_string.is_empty():
		out += "\n2D Antialiasing: %s" % antialiasing_2d_string

	return out


## Update hardware/software information label (this never changes at runtime).
func update_information_label() -> void:
	var adapter_string := ""
	if RenderingServer.get_video_adapter_vendor().trim_suffix(" Corporation") in RenderingServer.get_video_adapter_name():
		adapter_string = RenderingServer.get_video_adapter_name().trim_suffix("/PCIe/SSE2")
	else:
		adapter_string = RenderingServer.get_video_adapter_vendor() + " - " + RenderingServer.get_video_adapter_name().trim_suffix("/PCIe/SSE2")

	var driver_info := OS.get_video_adapter_driver_info()
	var driver_info_string := driver_info[1] if driver_info.size() >= 2 else "(unknown)"

	var release_string := ""
	if OS.has_feature("editor"):
		release_string = "editor"
	elif OS.has_feature("debug"):
		release_string = "debug"
	else:
		release_string = "release"

	var rendering_method := str(ProjectSettings.get_setting_with_override("rendering/renderer/rendering_method"))
	var rendering_driver := str(ProjectSettings.get_setting_with_override("rendering/rendering_device/driver"))
	var graphics_api_string := rendering_driver
	if rendering_method != "gl_compatibility":
		if rendering_driver == "d3d12":
			graphics_api_string = "Direct3D 12"
		elif rendering_driver == "metal":
			graphics_api_string = "Metal"
		elif rendering_driver == "vulkan":
			if OS.has_feature("macos") or OS.has_feature("ios"):
				graphics_api_string = "Vulkan via MoltenVK"
			else:
				graphics_api_string = "Vulkan"
	else:
		if rendering_driver == "opengl3_angle":
			graphics_api_string = "OpenGL via ANGLE"
		elif OS.has_feature("mobile") or rendering_driver == "opengl3_es":
			graphics_api_string = "OpenGL ES"
		elif OS.has_feature("web"):
			graphics_api_string = "WebGL"
		elif rendering_driver == "opengl3":
			graphics_api_string = "OpenGL"

	# Safe to run on the worker thread: scene node updates are deferred to the main thread.
	information.set_deferred(&"text",
			"%s, %d threads\n" % [OS.get_processor_name().replace("(R)", "").replace("(TM)", ""), OS.get_processor_count()]
			+ "%s %s (%s %s), %s %s\n" % [OS.get_name(), "64-bit" if OS.has_feature("64") else "32-bit", release_string, "double" if OS.has_feature("double") else "single", graphics_api_string, RenderingServer.get_video_adapter_api_version()]
			+ "%s, %s" % [adapter_string, driver_info_string]
	)


func _fps_graph_draw() -> void:
	var fps_polyline := PackedVector2Array()
	fps_polyline.resize(HISTORY_NUM_FRAMES)
	for fps_index in fps_history.size():
		fps_polyline[fps_index] = Vector2(
				remap(fps_index, 0, fps_history.size(), 0, GRAPH_SIZE.x),
				remap(clampf(fps_history[fps_index], GRAPH_MIN_FPS, GRAPH_MAX_FPS), GRAPH_MIN_FPS, GRAPH_MAX_FPS, GRAPH_SIZE.y, 0.0)
		)
	fps_graph.draw_polyline(fps_polyline, frame_time_gradient.sample(remap(frames_per_second, GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0)), 1.0)


func _total_graph_draw() -> void:
	var total_polyline := PackedVector2Array()
	total_polyline.resize(HISTORY_NUM_FRAMES)
	for total_index in frame_history_total.size():
		total_polyline[total_index] = Vector2(
				remap(total_index, 0, frame_history_total.size(), 0, GRAPH_SIZE.x),
				remap(clampf(frame_history_total[total_index], GRAPH_MIN_FPS, GRAPH_MAX_FPS), GRAPH_MIN_FPS, GRAPH_MAX_FPS, GRAPH_SIZE.y, 0.0)
		)
	total_graph.draw_polyline(total_polyline, frame_time_gradient.sample(remap(1000.0 / maxf(frametime_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0)), 1.0)


func _cpu_graph_draw() -> void:
	var cpu_polyline := PackedVector2Array()
	cpu_polyline.resize(HISTORY_NUM_FRAMES)
	for cpu_index in frame_history_cpu.size():
		cpu_polyline[cpu_index] = Vector2(
				remap(cpu_index, 0, frame_history_cpu.size(), 0, GRAPH_SIZE.x),
				remap(clampf(frame_history_cpu[cpu_index], GRAPH_MIN_FPS, GRAPH_MAX_FPS), GRAPH_MIN_FPS, GRAPH_MAX_FPS, GRAPH_SIZE.y, 0.0)
		)
	cpu_graph.draw_polyline(cpu_polyline, frame_time_gradient.sample(remap(1000.0 / maxf(frametime_cpu_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0)), 1.0)


func _gpu_graph_draw() -> void:
	if not _has_gpu_sample:
		return
	var gpu_polyline := PackedVector2Array()
	gpu_polyline.resize(HISTORY_NUM_FRAMES)
	for gpu_index in frame_history_gpu.size():
		gpu_polyline[gpu_index] = Vector2(
				remap(gpu_index, 0, frame_history_gpu.size(), 0, GRAPH_SIZE.x),
				remap(clampf(frame_history_gpu[gpu_index], GRAPH_MIN_FPS, GRAPH_MAX_FPS), GRAPH_MIN_FPS, GRAPH_MAX_FPS, GRAPH_SIZE.y, 0.0)
		)
	gpu_graph.draw_polyline(gpu_polyline, frame_time_gradient.sample(remap(1000.0 / maxf(frametime_gpu_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0)), 1.0)


func _pacing_graph_draw() -> void:
	if pacing_graph == null:
		return
	var sz := pacing_graph.size
	var plot_w := maxf(sz.x - PACING_LABEL_WIDTH, 10.0)
	var plot_h := maxf(sz.y - 2.0, 10.0)
	var plot_rect := Rect2(0.0, 1.0, plot_w, plot_h)

	pacing_graph.draw_rect(plot_rect, PACING_BG_COLOR, true)

	# 16.7 ms (60 FPS) and 33.3 ms (30 FPS) horizontal reference lines.
	var y60 := 1.0 + pacing_y(PACING_GUIDE_60_MS, plot_h)
	var y30 := 1.0 + pacing_y(PACING_GUIDE_30_MS, plot_h)
	pacing_graph.draw_line(Vector2(0.0, y60), Vector2(plot_w, y60), PACING_GUIDE_60_COLOR, 1.0)
	pacing_graph.draw_line(Vector2(0.0, y30), Vector2(plot_w, y30), PACING_GUIDE_30_COLOR, 1.0)
	# Center vertical divider.
	var mid_x := plot_w * 0.5
	pacing_graph.draw_line(Vector2(mid_x, 1.0), Vector2(mid_x, 1.0 + plot_h), PACING_CENTER_COLOR, 1.0)

	# Stepped cyan frame-time waveform.
	var samples := _ordered_pacing_samples()
	if samples.size() >= 2:
		var pts := build_pacing_polyline(samples, Vector2(plot_w, plot_h))
		for i in pts.size():
			pts[i].y += 1.0
		pacing_graph.draw_polyline(pts, PACING_WAVE_COLOR, 1.5)

	# Crisp outer frame and right-edge ms scale ticks (0 / 16.7 / 33.3 / 50).
	pacing_graph.draw_rect(plot_rect, PACING_BORDER_COLOR, false, 1.0)
	var font := pacing_graph.get_theme_default_font()
	if font != null:
		var lx := plot_w + 4.0
		pacing_graph.draw_string(font, Vector2(lx, 10.0), "0", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, PACING_BORDER_COLOR)
		pacing_graph.draw_string(font, Vector2(lx, y60 + 3.0), "16.7", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, Color(0.65, 0.96, 0.72, 0.92))
		pacing_graph.draw_string(font, Vector2(lx, y30 + 3.0), "33.3", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, Color(1.0, 0.85, 0.48, 0.92))
		pacing_graph.draw_string(font, Vector2(lx, plot_h), "50", HORIZONTAL_ALIGNMENT_LEFT, -1, 10, PACING_BORDER_COLOR)


func _process(delta: float) -> void:
	var now_usec := Time.get_ticks_usec()
	if visible:
		# Difference between the last two rendered frames in milliseconds.
		var frametime := (now_usec - last_tick) * 0.001 if last_tick > 0 else maxf(delta * 1000.0, 0.001)
		frametime = maxf(frametime, 0.001)

		frame_history_total.push_back(frametime)
		if frame_history_total.size() > HISTORY_NUM_FRAMES:
			frame_history_total.pop_front()

		frametime_avg = frame_history_total.reduce(sum_func) / frame_history_total.size()
		frames_per_second = 1000.0 / maxf(frametime_avg, 0.001)
		fps_history.push_back(frames_per_second)
		if fps_history.size() > HISTORY_NUM_FRAMES:
			fps_history.pop_front()

		fps.text = str(floor(frames_per_second)) + " FPS"
		var frame_time_color := frame_time_gradient.sample(remap(frames_per_second, GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))
		fps.modulate = frame_time_color

		frame_time.text = str(frametime).pad_decimals(2) + " mspf"
		frame_time.modulate = frame_time_color

		var vsync_string := ""
		match DisplayServer.window_get_vsync_mode():
			DisplayServer.VSYNC_ENABLED:
				vsync_string = "V-Sync"
			DisplayServer.VSYNC_ADAPTIVE:
				vsync_string = "Adaptive V-Sync"
			DisplayServer.VSYNC_MAILBOX:
				vsync_string = "Mailbox V-Sync"

		if Engine.max_fps > 0 or OS.low_processor_usage_mode:
			var low_processor_max_fps := roundi(1000000.0 / OS.low_processor_usage_mode_sleep_usec)
			var fps_cap := low_processor_max_fps
			if Engine.max_fps > 0:
				fps_cap = mini(Engine.max_fps, low_processor_max_fps)
			frame_time.text += " (cap: " + str(fps_cap) + " FPS"
			if not vsync_string.is_empty():
				frame_time.text += " + " + vsync_string
			frame_time.text += ")"
		elif not vsync_string.is_empty():
			frame_time.text += " (" + vsync_string + ")"

		if style >= Style.VISIBLE_DETAILED:
			_process_detailed(delta, frametime)

	last_tick = now_usec


func _process_detailed(delta: float, frametime: float) -> void:
	fps_graph.queue_redraw()
	total_graph.queue_redraw()
	cpu_graph.queue_redraw()
	gpu_graph.queue_redraw()

	if show_frame_pacing:
		if not pause_pacing_recording:
			_record_pacing_sample(frametime)
		if pacing_graph != null:
			pacing_graph.queue_redraw()
		_pacing_summary_timer += delta
		if _pacing_summary_timer >= PACING_SUMMARY_INTERVAL_SEC:
			_pacing_summary_timer = 0.0
			_refresh_pacing_summary()

	# Frametimes are colored following FPS logic (red = 10 FPS, yellow = 60 FPS, green = 110 FPS, cyan = 160 FPS).
	frame_history_total_avg.text = str(frametime_avg).pad_decimals(2)
	frame_history_total_avg.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	var frametime_min: float = frame_history_total.min()
	frame_history_total_min.text = str(frametime_min).pad_decimals(2)
	frame_history_total_min.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_min, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	var frametime_max: float = frame_history_total.max()
	frame_history_total_max.text = str(frametime_max).pad_decimals(2)
	frame_history_total_max.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_max, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	frame_history_total_last.text = str(frametime).pad_decimals(2)
	frame_history_total_last.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	var viewport_rid := get_viewport().get_viewport_rid()
	if _is_headless:
		frame_history_cpu_avg.text = unavailable_text
		frame_history_cpu_min.text = unavailable_text
		frame_history_cpu_max.text = unavailable_text
		frame_history_cpu_last.text = unavailable_text
		frame_history_cpu_avg.modulate = UNAVAILABLE_COLOR
		frame_history_cpu_min.modulate = UNAVAILABLE_COLOR
		frame_history_cpu_max.modulate = UNAVAILABLE_COLOR
		frame_history_cpu_last.modulate = UNAVAILABLE_COLOR
	else:
		var frametime_cpu := RenderingServer.viewport_get_measured_render_time_cpu(viewport_rid) + RenderingServer.get_frame_setup_time_cpu()
		frame_history_cpu.push_back(frametime_cpu)
		if frame_history_cpu.size() > HISTORY_NUM_FRAMES:
			frame_history_cpu.pop_front()

		frametime_cpu_avg = frame_history_cpu.reduce(sum_func) / frame_history_cpu.size()
		frame_history_cpu_avg.text = str(frametime_cpu_avg).pad_decimals(2)
		frame_history_cpu_avg.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_cpu_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

		var frametime_cpu_min: float = frame_history_cpu.min()
		frame_history_cpu_min.text = str(frametime_cpu_min).pad_decimals(2)
		frame_history_cpu_min.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_cpu_min, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

		var frametime_cpu_max: float = frame_history_cpu.max()
		frame_history_cpu_max.text = str(frametime_cpu_max).pad_decimals(2)
		frame_history_cpu_max.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_cpu_max, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

		frame_history_cpu_last.text = str(frametime_cpu).pad_decimals(2)
		frame_history_cpu_last.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_cpu, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	_process_gpu_timing(delta, viewport_rid)
	frame_number.text = "Frame: " + str(Engine.get_frames_drawn())


func _process_gpu_timing(delta: float, viewport_rid: RID) -> void:
	var native_gpu := 0.0 if _is_headless else RenderingServer.viewport_get_measured_render_time_gpu(viewport_rid)
	var step := next_gpu_mode(_gpu_mode, native_gpu, _gpu_blind_frames, _has_rd, _is_headless)
	var next_mode: GpuMode = step["mode"]
	_gpu_blind_frames = int(step["blind_frames"])
	if next_mode != _gpu_mode:
		_gpu_mode = next_mode
		_apply_gpu_mode_labels()
		_gpu_labels_dirty = true
		if _gpu_mode == GpuMode.ESTIMATED:
			_gpu_sync_elapsed = gpu_sync_interval_sec  # Take the first estimated sample right away.

	if bool(step["valid_native"]):
		_push_gpu_sample(native_gpu)
	elif _gpu_mode == GpuMode.ESTIMATED:
		_gpu_sync_elapsed += delta
		var suppressed := gpu_sync_suppressed.is_valid() and bool(gpu_sync_suppressed.call())
		if _gpu_sync_elapsed >= gpu_sync_interval_sec and not _gpu_sync_probing and not suppressed:
			_gpu_sync_elapsed = 0.0
			_sample_gpu_sync()
		elif _has_gpu_sample:
			frame_history_gpu.push_back(_last_gpu_ms)
			if frame_history_gpu.size() > HISTORY_NUM_FRAMES:
				frame_history_gpu.pop_front()

	if _gpu_labels_dirty:
		_refresh_gpu_cells()


func _push_gpu_sample(ms: float) -> void:
	var clamped := maxf(ms, 0.001)
	if not _has_gpu_sample:
		_has_gpu_sample = true
		frame_history_gpu.resize(HISTORY_NUM_FRAMES)
		frame_history_gpu.fill(clamped)
	else:
		frame_history_gpu.push_back(clamped)
		if frame_history_gpu.size() > HISTORY_NUM_FRAMES:
			frame_history_gpu.pop_front()
	_last_gpu_ms = clamped
	_gpu_labels_dirty = true


func _apply_gpu_mode_labels() -> void:
	if gpu_header != null:
		gpu_header.text = gpu_estimated_header if _gpu_mode == GpuMode.ESTIMATED else "GPU:"
	if gpu_graph_title != null:
		gpu_graph_title.text = gpu_estimated_graph_title if _gpu_mode == GpuMode.ESTIMATED else "GPU: "


func _refresh_gpu_cells() -> void:
	_gpu_labels_dirty = false
	if not _has_gpu_sample:
		frame_history_gpu_avg.text = unavailable_text
		frame_history_gpu_min.text = unavailable_text
		frame_history_gpu_max.text = unavailable_text
		frame_history_gpu_last.text = unavailable_text
		frame_history_gpu_avg.modulate = UNAVAILABLE_COLOR
		frame_history_gpu_min.modulate = UNAVAILABLE_COLOR
		frame_history_gpu_max.modulate = UNAVAILABLE_COLOR
		frame_history_gpu_last.modulate = UNAVAILABLE_COLOR
		return

	frametime_gpu_avg = frame_history_gpu.reduce(sum_func) / frame_history_gpu.size()
	var gpu_min: float = frame_history_gpu.min()
	var gpu_max: float = frame_history_gpu.max()

	frame_history_gpu_avg.text = str(frametime_gpu_avg).pad_decimals(2)
	frame_history_gpu_avg.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(frametime_gpu_avg, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	frame_history_gpu_min.text = str(gpu_min).pad_decimals(2)
	frame_history_gpu_min.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(gpu_min, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	frame_history_gpu_max.text = str(gpu_max).pad_decimals(2)
	frame_history_gpu_max.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(gpu_max, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))

	frame_history_gpu_last.text = str(_last_gpu_ms).pad_decimals(2)
	frame_history_gpu_last.modulate = frame_time_gradient.sample(remap(1000.0 / maxf(_last_gpu_ms, 0.001), GRAPH_MIN_FPS, GRAPH_MAX_FPS, 0.0, 1.0))


func _sample_gpu_sync() -> void:
	var rd := RenderingServer.get_rendering_device()
	if rd == null:
		_gpu_mode = GpuMode.UNAVAILABLE
		_apply_gpu_mode_labels()
		_gpu_labels_dirty = true
		return
	if not _gpu_sync_buf.is_valid():
		_gpu_sync_buf = rd.storage_buffer_create(16)
	_gpu_sync_probing = true
	await RenderingServer.frame_post_draw
	var suppressed := gpu_sync_suppressed.is_valid() and bool(gpu_sync_suppressed.call())
	if not is_inside_tree() or not visible or style < Style.VISIBLE_DETAILED or suppressed:
		_gpu_sync_probing = false
		return
	var t0 := Time.get_ticks_usec()
	rd.buffer_get_data(_gpu_sync_buf)
	var cost_ms := (Time.get_ticks_usec() - t0) / 1000.0
	_gpu_sync_probing = false
	if is_inside_tree() and cost_ms > 0.0:
		_push_gpu_sample(cost_ms)


func _record_pacing_sample(frametime_ms: float) -> void:
	var cap := _pacing_ring.size()
	if cap <= 0:
		return
	_pacing_ring[_pacing_head] = frametime_ms
	_pacing_head = (_pacing_head + 1) % cap
	if _pacing_count < cap:
		_pacing_count += 1


func _ordered_pacing_samples() -> PackedFloat32Array:
	var cap := _pacing_ring.size()
	if _pacing_count <= 0 or cap <= 0:
		_pacing_ordered.resize(0)
		return _pacing_ordered
	if _pacing_ordered.size() != _pacing_count:
		_pacing_ordered.resize(_pacing_count)
	var start := (_pacing_head - _pacing_count + cap) % cap
	for i in _pacing_count:
		_pacing_ordered[i] = _pacing_ring[(start + i) % cap]
	return _pacing_ordered


func _refresh_pacing_summary() -> void:
	if pacing_summary == null:
		return
	var text := ""
	if _is_headless:
		text = "Pacing: %s" % unavailable_text
	else:
		var stats := compute_frame_pacing(_ordered_pacing_samples())
		if bool(stats.get("valid", false)):
			text = "Pacing: 1%% low %.0f FPS (%.1f ms) | jitter %.2f ms | spikes %d" % [
					float(stats["low1_fps"]), float(stats["p99_ms"]),
					float(stats["jitter_ms"]), int(stats["spikes"]),
			]
		else:
			text = "Pacing: %s" % unavailable_text
	if text != _last_pacing_text:
		_last_pacing_text = text
		pacing_summary.text = text


## State transition helper for GPU render-time measurement (native vs sync estimation fallback).
static func next_gpu_mode(current: GpuMode, native_gpu_ms: float, blind_frames: int,
		has_rd: bool, is_headless: bool) -> Dictionary:
	if is_headless or not has_rd:
		return {"mode": GpuMode.UNAVAILABLE, "blind_frames": 0, "valid_native": false}
	if native_gpu_ms > 0.0:
		return {"mode": GpuMode.NATIVE, "blind_frames": 0, "valid_native": true}
	if current == GpuMode.ESTIMATED:
		return {"mode": GpuMode.ESTIMATED, "blind_frames": blind_frames, "valid_native": false}
	var next_blind := blind_frames + 1
	if next_blind >= GPU_BLIND_LIMIT:
		return {"mode": GpuMode.ESTIMATED, "blind_frames": next_blind, "valid_native": false}
	var keep_mode := current if current == GpuMode.NATIVE else GpuMode.PENDING
	return {"mode": keep_mode, "blind_frames": next_blind, "valid_native": false}


## Compute frame pacing metrics: median, 99th percentile (1% low), mean frame-to-frame delta (jitter), and spikes.
static func compute_frame_pacing(samples: PackedFloat32Array) -> Dictionary:
	var n := samples.size()
	if n == 0:
		return {"valid": false, "median_ms": 0.0, "p99_ms": 0.0, "low1_fps": 0.0, "jitter_ms": 0.0, "max_delta_ms": 0.0, "spikes": 0}
	var sorted := samples.duplicate()
	sorted.sort()
	var mid := n / 2
	var med := sorted[mid] if n % 2 == 1 else (sorted[mid - 1] + sorted[mid]) * 0.5
	var p99_idx := clampi(ceili(n * 0.99) - 1, 0, n - 1)
	var p99 := sorted[p99_idx]
	var delta_sum := 0.0
	var max_delta := 0.0
	var spike_threshold := clampf(med * 1.5, med + 4.0, med + 8.0)
	var spikes := 0
	for i in n:
		if samples[i] > spike_threshold:
			spikes += 1
		if i > 0:
			var d := absf(samples[i] - samples[i - 1])
			delta_sum += d
			max_delta = maxf(max_delta, d)
	var jitter := delta_sum / float(n - 1) if n > 1 else 0.0
	return {
		"valid": true,
		"median_ms": med,
		"p99_ms": p99,
		"low1_fps": 1000.0 / maxf(p99, 0.001),
		"jitter_ms": jitter,
		"max_delta_ms": max_delta,
		"spikes": spikes,
	}


## Map frame time in milliseconds onto the vertical graph axis (0 ms at top, `max_ms` at bottom).
static func pacing_y(ms: float, height: float, max_ms := PACING_MAX_MS) -> float:
	if max_ms <= 0.0 or height <= 0.0:
		return 0.0
	return clampf(ms / max_ms, 0.0, 1.0) * height


## Build a stepped polyline (`2 * N` points) so alternating frame-time judder renders as crisp square waves.
static func build_pacing_polyline(samples: PackedFloat32Array, graph_size: Vector2, max_ms := PACING_MAX_MS) -> PackedVector2Array:
	var n := samples.size()
	var out := PackedVector2Array()
	if n == 0 or graph_size.x <= 0.0 or graph_size.y <= 0.0:
		return out
	out.resize(n * 2)
	var step_x := graph_size.x / float(n)
	for i in n:
		var y := pacing_y(samples[i], graph_size.y, max_ms)
		out[i * 2] = Vector2(step_x * float(i), y)
		out[i * 2 + 1] = Vector2(step_x * float(i + 1), y)
	return out


func _on_visibility_changed() -> void:
	if visible:
		# Reset graphs to prevent them from looking strange before `HISTORY_NUM_FRAMES` frames
		# have been drawn.
		var frametime_last := maxf((Time.get_ticks_usec() - last_tick) * 0.001 if last_tick > 0 else 16.67, 0.1)
		fps_history.resize(HISTORY_NUM_FRAMES)
		fps_history.fill(1000.0 / frametime_last)
		frame_history_total.resize(HISTORY_NUM_FRAMES)
		frame_history_total.fill(frametime_last)
		frame_history_cpu.resize(HISTORY_NUM_FRAMES)
		var viewport_rid := get_viewport().get_viewport_rid()
		if not _is_headless:
			ensure_gpu_measurement()
			frame_history_cpu.fill(RenderingServer.viewport_get_measured_render_time_cpu(viewport_rid) + RenderingServer.get_frame_setup_time_cpu())
		else:
			frame_history_cpu.fill(0.0)
		frame_history_gpu.resize(HISTORY_NUM_FRAMES)
		if _has_gpu_sample:
			frame_history_gpu.fill(_last_gpu_ms)
		else:
			frame_history_gpu.fill(0.0)
		_pacing_head = 0
		_pacing_count = 0
		_pacing_summary_timer = PACING_SUMMARY_INTERVAL_SEC
		_gpu_labels_dirty = true
		_refresh_gpu_cells()
		_refresh_pacing_summary()
