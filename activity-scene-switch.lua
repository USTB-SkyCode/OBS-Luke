--[[
	Activity Scene Switch

	Switches scenes based on system-wide mouse and keyboard activity:

	* when input happened within the activity window, switch to the
	  "active" scene
	* when no input has been seen for X seconds, switch to the
	  "away" scene

	Optional screen change detection: a small GDI thumbnail of the screen
	is captured at a low rate and compared with a dHash. While the screen
	keeps changing, the "away" state is prevented. Screen changes never
	switch back to the "active" scene, so an animated away scene cannot
	cause the script to fight itself.

	Optional source monitoring: the display capture in the active scene and
	the video capture device in the away scene are rendered into a small
	off-screen texture and checked for frozen frames and missing signal.
	It logs state changes and shows a popup, and never switches scenes by
	itself.

	Windows only. Input idle time is read from the Win32 function
	GetLastInputInfo through LuaJIT FFI, which the Lua interpreter
	bundled with OBS provides.
]]

obs = obslua

--------------------------------------------------------------------------
-- Settings

active_scene_name = ""
away_scene_name   = ""
poll_seconds      = 0.2
active_seconds    = 0.4
away_seconds      = 10
screen_compare    = true
screen_area       = "primary" -- "primary" or "all"
capture_seconds   = 2
hash_threshold    = 4

source_monitor       = false
source_stale_seconds = 60

--------------------------------------------------------------------------
-- Runtime state

local ffi = nil
local obs_cdef_ok = true

do
	local ok, mod = pcall(require, "ffi")
	if ok then
		ffi = mod
	end
end

if ffi ~= nil then
	ffi.cdef[[
		typedef struct { uint32_t cbSize; uint32_t dwTime; } LASTINPUTINFO;

		uint32_t GetTickCount(void);
		int GetLastInputInfo(LASTINPUTINFO *plii);

		int GetSystemMetrics(int index);
		void *GetDC(void *hwnd);
		int ReleaseDC(void *hwnd, void *hdc);

		typedef struct {
			uint32_t biSize;
			int32_t biWidth;
			int32_t biHeight;
			uint16_t biPlanes;
			uint16_t biBitCount;
			uint32_t biCompression;
			uint32_t biSizeImage;
			int32_t biXPelsPerMeter;
			int32_t biYPelsPerMeter;
			uint32_t biClrUsed;
			uint32_t biClrImportant;
		} BITMAPINFOHEADER;

		typedef struct {
			BITMAPINFOHEADER bmiHeader;
			uint32_t bmiColors[3];
		} BITMAPINFO;

		void *CreateCompatibleDC(void *hdc);
		int DeleteDC(void *hdc);
		void *CreateDIBSection(void *hdc, BITMAPINFO *pbmi, uint32_t usage, void **ppvBits, void *hSection, uint32_t offset);
		int DeleteObject(void *handle);
		void *SelectObject(void *hdc, void *obj);
		int StretchBlt(void *hdcDest, int32_t x, int32_t y, int32_t width, int32_t height, void *hdcSrc,
			int32_t src_x, int32_t src_y, int32_t src_width, int32_t src_height, uint32_t rop);
		int SetStretchBltMode(void *hdc, int32_t mode);
	]]

	-- libobs graphics symbols used by the source monitor. These are
	-- resolved from obs.dll at script load time.
	local ok_cdef, cdef_error = pcall(ffi.cdef, [[
		typedef struct obs_source obs_source_t;
		typedef struct gs_texrender gs_texrender_t;
		typedef struct gs_texture gs_texture_t;
		typedef struct gs_stagesurf gs_stagesurf_t;

		typedef struct { float x; float y; float z; float w; } LUKE_VEC4;

		obs_source_t *obs_get_source_by_name(const char *name);
		void obs_source_release(obs_source_t *source);
		bool obs_source_enabled(const obs_source_t *source);
		uint32_t obs_source_get_base_width(obs_source_t *source);
		uint32_t obs_source_get_base_height(obs_source_t *source);
		void obs_source_video_render(obs_source_t *source);
		void obs_source_inc_showing(obs_source_t *source);
		void obs_source_dec_showing(obs_source_t *source);
		bool obs_source_removed(const obs_source_t *source);

		void obs_enter_graphics(void);
		void obs_leave_graphics(void);

		gs_texrender_t *gs_texrender_create(int format, int zsformat);
		void gs_texrender_destroy(gs_texrender_t *texrender);
		void gs_texrender_reset(gs_texrender_t *texrender);
		bool gs_texrender_begin(gs_texrender_t *texrender, uint32_t cx, uint32_t cy);
		void gs_texrender_end(gs_texrender_t *texrender);
		gs_texture_t *gs_texrender_get_texture(const gs_texrender_t *texrender);

		gs_stagesurf_t *gs_stagesurface_create(uint32_t width, uint32_t height, int color_format);
		void gs_stagesurface_destroy(gs_stagesurf_t *stagesurf);
		void gs_stage_texture(gs_stagesurf_t *dst, gs_texture_t *src);
		bool gs_stagesurface_map(gs_stagesurf_t *stagesurf, uint8_t **data, uint32_t *linesize);
		void gs_stagesurface_unmap(gs_stagesurf_t *stagesurf);

		void gs_ortho(float left, float right, float top, float bottom, float znear, float zfar);
		void gs_clear(uint32_t clear_flags, const LUKE_VEC4 *color, float depth, uint8_t stencil);
		void gs_blend_state_push(void);
		void gs_blend_state_pop(void);
		void gs_blend_function(int src, int dest);
	]])
	if not ok_cdef and not tostring(cdef_error):find("redefine") then
		obs_cdef_ok = false
		obs.script_log(obs.LOG_WARNING,
			"OBS graphics FFI declarations failed, source monitoring disabled: " .. tostring(cdef_error))
	end
end

local user32          = nil
local kernel32        = nil
local gdi             = nil
local obs_lib         = nil
local last_input_info = nil

local mode             = "unknown" -- "unknown" | "active" | "away"
local timer_added      = false
local input_error_seen = false
local config_warnings = {}

-- GetTickCount() and LASTINPUTINFO.dwTime are 32-bit values and wrap
-- around every ~49.7 days.
local TICK_WRAP = 4294967296

-- Screen capture state
local capture_ready     = false
local capture_hdc       = nil
local capture_bitmap    = nil
local capture_old_bmp   = nil
local capture_px        = nil -- uint8_t* into the DIB section
local last_hash         = nil
local last_change_tick  = nil
local capture_countdown = 0
local capture_every     = 1
local capture_error_seen = false

-- Source monitor state
local source_ready           = false
local source_texrender       = nil
local source_stagesurf       = nil
local source_countdown       = 0
local source_every           = 1
local source_init_warned     = false
local source_init_retry_tick = nil
local source_entries         = {}
local alert_last_warned      = false

--------------------------------------------------------------------------
-- Constants

local SRCCOPY = 0x00CC0020
local HALFTONE = 4

local GS_RGBA         = 3
local GS_ZS_NONE      = 0
local GS_BLEND_ZERO   = 0
local GS_BLEND_ONE    = 1
local GS_CLEAR_COLOR  = 1

local SOURCE_WARMUP_MS      = 10000
local SOURCE_STATUS_LOG_MS  = 30000
local SOURCE_INIT_RETRY_MS  = 30000
local SOURCE_COMPARE_SECONDS = 2

local SOURCE_TYPE_BY_ROLE = {
	screen = "monitor_capture",
	camera = "dshow_input",
}

local SOURCE_ROLE_LABEL = {
	screen = "显示器采集",
	camera = "视频采集",
}

local SM_CXSCREEN        = 0
local SM_CYSCREEN        = 1
local SM_XVIRTUALSCREEN  = 76
local SM_YVIRTUALSCREEN  = 77
local SM_CXVIRTUALSCREEN = 78
local SM_CYVIRTUALSCREEN = 79

-- The screen is stretched into a 72x64 thumbnail which is divided into
-- 9x8 cells of 8x8 pixels. Per-cell luma feeds a 64 bit dHash (8 bit per
-- row, comparing neighboring cells).
local CAPTURE_CELLS_X = 9
local CAPTURE_CELLS_Y = 8
local CAPTURE_CELL_PX = 8
local CAPTURE_W = CAPTURE_CELLS_X * CAPTURE_CELL_PX
local CAPTURE_H = CAPTURE_CELLS_Y * CAPTURE_CELL_PX
local HASH_BITS = (CAPTURE_CELLS_X - 1) * CAPTURE_CELLS_Y

--------------------------------------------------------------------------
-- Helpers

local function clamp(value, min_value, max_value)
	if value < min_value then
		return min_value
	elseif value > max_value then
		return max_value
	end
	return value
end

-- Reads the system-wide input idle time in milliseconds and the current
-- tick, or nil when the system call fails.
local function read_idle_ms()
	if user32.GetLastInputInfo(last_input_info) == 0 then
		return nil
	end

	local now = tonumber(kernel32.GetTickCount())
	local last = tonumber(last_input_info.dwTime)

	-- The subtraction is done modulo 2^32 so the tick wraparound is
	-- handled correctly.
	return (now - last) % TICK_WRAP, now
end

local function current_scene_name()
	local scene = obs.obs_frontend_get_current_scene()
	if scene == nil then
		return nil
	end

	local name = obs.obs_source_get_name(scene)
	obs.obs_source_release(scene)

	return name
end

local function switch_to_scene(scene_name, state)
	-- state is "active" or "away" and is only used for logging
	if scene_name == nil or scene_name == "" then
		obs.script_log(obs.LOG_WARNING, "No " .. state .. " scene selected, skipping switch")
		return
	end

	local source = obs.obs_get_source_by_name(scene_name)
	if source == nil then
		obs.script_log(obs.LOG_WARNING, string.format(
			"Scene '%s' does not exist in the current scene collection, skipping switch to %s scene",
			scene_name, state))
		return
	end

	if obs.obs_source_get_id(source) ~= "scene" then
		obs.obs_source_release(source)
		obs.script_log(obs.LOG_WARNING, string.format(
			"Source '%s' is not a scene, skipping switch to %s scene", scene_name, state))
		return
	end

	if current_scene_name() == scene_name then
		obs.obs_source_release(source)
		obs.script_log(obs.LOG_INFO, string.format("Already on scene '%s', no switch needed", scene_name))
		return
	end

	obs.obs_frontend_set_current_scene(source)
	obs.obs_source_release(source)

	obs.script_log(obs.LOG_INFO, string.format("Switched to %s scene '%s'", state, scene_name))
end

--------------------------------------------------------------------------
-- Screen capture (GDI)

local function init_capture()
	if gdi == nil or ffi == nil then
		return false
	end

	local hdc = gdi.CreateCompatibleDC(nil)
	if hdc == nil then
		return false
	end

	local bmi = ffi.new("BITMAPINFO")
	bmi.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
	bmi.bmiHeader.biWidth = CAPTURE_W
	bmi.bmiHeader.biHeight = -CAPTURE_H -- top-down bitmap
	bmi.bmiHeader.biPlanes = 1
	bmi.bmiHeader.biBitCount = 32
	bmi.bmiHeader.biCompression = 0 -- BI_RGB

	local bits_ptr = ffi.new("void *[1]")
	local bitmap = gdi.CreateDIBSection(hdc, bmi, 0, bits_ptr, nil, 0)
	if bitmap == nil then
		gdi.DeleteDC(hdc)
		return false
	end

	capture_hdc = hdc
	capture_bitmap = bitmap
	capture_old_bmp = gdi.SelectObject(hdc, bitmap)
	capture_px = ffi.cast("uint8_t *", bits_ptr[0])

	gdi.SetStretchBltMode(hdc, HALFTONE)

	return true
end

local function destroy_capture()
	if capture_hdc ~= nil then
		if capture_old_bmp ~= nil then
			gdi.SelectObject(capture_hdc, capture_old_bmp)
		end
		if capture_bitmap ~= nil then
			gdi.DeleteObject(capture_bitmap)
		end
		gdi.DeleteDC(capture_hdc)
	end

	capture_hdc = nil
	capture_bitmap = nil
	capture_old_bmp = nil
	capture_px = nil
end

-- Returns x, y, width, height of the area to capture, or nil.
local function screen_rect()
	if screen_area == "all" then
		local x = user32.GetSystemMetrics(SM_XVIRTUALSCREEN)
		local y = user32.GetSystemMetrics(SM_YVIRTUALSCREEN)
		local w = user32.GetSystemMetrics(SM_CXVIRTUALSCREEN)
		local h = user32.GetSystemMetrics(SM_CYVIRTUALSCREEN)
		if w > 0 and h > 0 then
			return x, y, w, h
		end
	end

	local w = user32.GetSystemMetrics(SM_CXSCREEN)
	local h = user32.GetSystemMetrics(SM_CYSCREEN)
	if w <= 0 or h <= 0 then
		return nil
	end

	return 0, 0, w, h
end

-- Turns a 72x64 BGRA thumbnail into a 64 bit dHash.
local function screen_hash(px, linesize)
	if px == nil or linesize < CAPTURE_W * 4 then
		return nil
	end

	local luma = {}
	for cell_y = 0, CAPTURE_CELLS_Y - 1 do
		for cell_x = 0, CAPTURE_CELLS_X - 1 do
			local sum = 0
			for py = 0, CAPTURE_CELL_PX - 1 do
				local row = (cell_y * CAPTURE_CELL_PX + py) * linesize + cell_x * CAPTURE_CELL_PX * 4
				for pxx = 0, CAPTURE_CELL_PX - 1 do
					local offset = row + pxx * 4
					-- Luma-ish weights; only relative values are needed.
					sum = sum + px[offset + 2] * 77 + px[offset + 1] * 150 + px[offset] * 29
				end
			end
			luma[cell_y * CAPTURE_CELLS_X + cell_x + 1] = sum
		end
	end

	local hash = {}
	local n = 0
	for cell_y = 0, CAPTURE_CELLS_Y - 1 do
		for cell_x = 0, CAPTURE_CELLS_X - 2 do
			n = n + 1
			local left = cell_y * CAPTURE_CELLS_X + cell_x + 1
			hash[n] = luma[left + 1] > luma[left] and 1 or 0
		end
	end

	return hash
end

-- Captures the screen as a thumbnail and returns its dHash as a table of
-- HASH_BITS entries (0/1), or nil when the capture fails.
local function capture_hash()
	local x, y, w, h = screen_rect()
	if x == nil then
		return nil
	end

	local hdc_screen = user32.GetDC(nil)
	if hdc_screen == nil then
		return nil
	end

	local ok = gdi.StretchBlt(capture_hdc, 0, 0, CAPTURE_W, CAPTURE_H,
		hdc_screen, x, y, w, h, SRCCOPY)
	user32.ReleaseDC(nil, hdc_screen)

	if ok == 0 then
		return nil
	end

	return screen_hash(capture_px, CAPTURE_W * 4)
end

local function hash_distance(a, b)
	local d = 0
	for i = 1, HASH_BITS do
		if a[i] ~= b[i] then
			d = d + 1
		end
	end
	return d
end

--------------------------------------------------------------------------
-- Source monitoring (libobs off-screen render)

local function elapsed_ms(now, before)
	if before == nil then
		return nil
	end
	return (now - before) % TICK_WRAP
end

local function ensure_source_capture()
	if source_ready then
		return true
	end
	if obs_lib == nil or not obs_cdef_ok then
		return false
	end

	obs_lib.obs_enter_graphics()
	local texrender = obs_lib.gs_texrender_create(GS_RGBA, GS_ZS_NONE)
	local stagesurf = obs_lib.gs_stagesurface_create(CAPTURE_W, CAPTURE_H, GS_RGBA)
	obs_lib.obs_leave_graphics()

	if texrender == nil or stagesurf == nil then
		obs_lib.obs_enter_graphics()
		if texrender ~= nil then
			obs_lib.gs_texrender_destroy(texrender)
		end
		if stagesurf ~= nil then
			obs_lib.gs_stagesurface_destroy(stagesurf)
		end
		obs_lib.obs_leave_graphics()
		return false
	end

	source_texrender = texrender
	source_stagesurf = stagesurf
	source_ready = true
	return true
end

local function destroy_source_capture()
	if obs_lib ~= nil and (source_texrender ~= nil or source_stagesurf ~= nil) then
		obs_lib.obs_enter_graphics()
		if source_texrender ~= nil then
			obs_lib.gs_texrender_destroy(source_texrender)
		end
		if source_stagesurf ~= nil then
			obs_lib.gs_stagesurface_destroy(source_stagesurf)
		end
		obs_lib.obs_leave_graphics()
	end

	source_texrender = nil
	source_stagesurf = nil
	source_ready = false
end

-- Returns an exact signature of every pixel in the 72x64 thumbnail. Any
-- byte change counts, so sensor noise keeps the signature moving.
local function source_signature(px, linesize)
	if px == nil or linesize < CAPTURE_W * 4 then
		return nil
	end

	local signature = 0xcbf29ce4
	for y = 0, CAPTURE_H - 1 do
		local row = y * linesize
		for offset = row, row + CAPTURE_W * 4 - 1 do
			signature = (signature % 0x1000000) * 0x193 + px[offset]
		end
	end
	return signature
end

local function source_snapshot(source, width, height)
	if obs_lib == nil or not source_ready then
		return nil
	end

	local clear_color = ffi.new("LUKE_VEC4[1]")
	clear_color[0].x = 0.0
	clear_color[0].y = 0.0
	clear_color[0].z = 0.0
	clear_color[0].w = 0.0

	local signature = nil

	obs_lib.obs_enter_graphics()
	local ok_render, render_error = pcall(function()
		obs_lib.gs_texrender_reset(source_texrender)
		if obs_lib.gs_texrender_begin(source_texrender, CAPTURE_W, CAPTURE_H) then
			obs_lib.gs_clear(GS_CLEAR_COLOR, clear_color, 0.0, 0)
			obs_lib.gs_ortho(0.0, width, 0.0, height, -100.0, 100.0)
			obs_lib.gs_blend_state_push()
			obs_lib.gs_blend_function(GS_BLEND_ONE, GS_BLEND_ZERO)
			obs_lib.obs_source_video_render(source)
			obs_lib.gs_blend_state_pop()
			obs_lib.gs_texrender_end(source_texrender)

			local texture = obs_lib.gs_texrender_get_texture(source_texrender)
			if texture ~= nil then
				obs_lib.gs_stage_texture(source_stagesurf, texture)
				local data_ptr = ffi.new("uint8_t*[1]")
				local linesize_ptr = ffi.new("uint32_t[1]")
				if obs_lib.gs_stagesurface_map(source_stagesurf, data_ptr, linesize_ptr) then
					signature = source_signature(data_ptr[0], tonumber(linesize_ptr[0]))
					obs_lib.gs_stagesurface_unmap(source_stagesurf)
				end
			end
		end
	end)
	obs_lib.obs_leave_graphics()

	if not ok_render then
		error(render_error, 0)
	end

	return signature
end

local function release_source_entry(entry)
	if entry.source ~= nil then
		obs_lib.obs_source_dec_showing(entry.source)
		obs_lib.obs_source_release(entry.source)
		entry.source = nil
	end
end

local function make_source_entry(role)
	return {
		role = role,
		source_name = nil,
		source = nil,
		activated_tick = nil,
		last_signature = nil,
		last_change_tick = nil,
		last_status_tick = nil,
		last_state = nil,
		was_bad = false,
		bad_text = nil,
	}
end

local function build_source_entries()
	source_entries = {
		make_source_entry("screen"),
		make_source_entry("camera"),
	}
end

local function release_all_source_entries()
	for _, entry in ipairs(source_entries) do
		release_source_entry(entry)
	end
	source_entries = {}
end

local function source_scene_name(entry)
	if entry.role == "screen" then
		return active_scene_name
	end
	return away_scene_name
end

local function format_source_where(entry)
	local scene_name = source_scene_name(entry)
	if scene_name == "" then
		return ""
	end
	return string.format(" in scene '%s'", scene_name)
end

local function source_display_name(entry)
	return entry.source_name or SOURCE_ROLE_LABEL[entry.role]
end

-- Looks for the role's source type in its scene. Returns the source name,
-- or nil plus a reason. A hidden match is returned with reason "hidden".
local function find_role_source(entry)
	local scene_name = source_scene_name(entry)
	local scene_source = obs.obs_get_source_by_name(scene_name)
	if scene_source == nil then
		return nil, "scene_missing"
	end

	local scene = obs.obs_scene_from_source(scene_source)
	if scene == nil then
		obs.obs_source_release(scene_source)
		return nil, "scene_invalid"
	end

	local role_type = SOURCE_TYPE_BY_ROLE[entry.role]
	local hidden_name = nil
	local found_name = nil

	local sources = obs.obs_enum_sources()
	if sources ~= nil then
		for _, source in ipairs(sources) do
			if obs.obs_source_get_id(source) == role_type then
				local name = obs.obs_source_get_name(source)
				local item = obs.obs_scene_find_source(scene, name)
				if item ~= nil then
					if obs.obs_sceneitem_visible(item) then
						found_name = name
						break
					elseif hidden_name == nil then
						hidden_name = name
					end
				end
			end
		end
		obs.source_list_release(sources)
	end
	obs.obs_source_release(scene_source)

	if found_name ~= nil then
		return found_name, nil
	end
	if hidden_name ~= nil then
		return hidden_name, "hidden"
	end
	return nil, "missing"
end

local function acquire_source_entry(entry, now)
	local source = obs_lib.obs_get_source_by_name(entry.source_name)
	if source == nil then
		return false, "missing"
	end
	if obs_lib.obs_source_removed(source) then
		obs_lib.obs_source_release(source)
		return false, "missing"
	end

	obs_lib.obs_source_inc_showing(source)
	entry.source = source
	entry.activated_tick = now
	entry.last_signature = nil
	entry.last_change_tick = nil
	entry.last_status_tick = nil

	obs.script_log(obs.LOG_INFO, string.format(
		"Source monitor: watching %s source '%s'%s",
		entry.role, entry.source_name, format_source_where(entry)))
	return true, nil
end

local function source_bad_text(entry, reason)
	local role = entry.role == "screen" and "屏幕源" or "摄像头源"
	local name = source_display_name(entry)
	local scene = source_scene_name(entry)

	if reason == "missing" then
		return string.format("%s“%s”未找到。", role, name)
	elseif reason == "scene_missing" then
		return string.format("%s“%s”所在的场景“%s”未找到。", role, name, scene)
	elseif reason == "scene_invalid" then
		return string.format("%s“%s”所在的场景“%s”不是场景。", role, name, scene)
	elseif reason == "hidden" then
		return string.format("%s“%s”在场景“%s”中被隐藏。", role, name, scene)
	elseif reason == "disabled" then
		return string.format("%s“%s”被禁用。", role, name)
	elseif reason == "no_signal" then
		return string.format("%s“%s”没有信号。", role, name)
	elseif reason == "capture_error" then
		return string.format("%s“%s”画面读取失败。", role, name)
	elseif reason == "unchanged" then
		return string.format("%s“%s”连续 %.0f 秒没有画面变化。",
			role, name, source_stale_seconds)
	end

	return string.format("%s“%s”状态异常。", role, name)
end

local function source_bad_detail(entry, reason, extra)
	local scene_name = source_scene_name(entry)
	if reason == "missing" then
		return "source not found"
	elseif reason == "scene_missing" then
		return string.format("scene '%s' not found", scene_name)
	elseif reason == "scene_invalid" then
		return string.format("'%s' is not a scene", scene_name)
	elseif reason == "hidden" then
		return string.format("source hidden in scene '%s'", scene_name)
	elseif reason == "disabled" then
		return "source disabled"
	elseif reason == "no_signal" then
		return "no signal" .. (extra and (" (" .. extra .. ")") or "")
	elseif reason == "capture_error" then
		return "capture failed"
	elseif reason == "unchanged" then
		return "no pixel change" .. (extra and (" (" .. extra .. ")") or "")
	end

	return "unknown state"
end

local function show_alert(message)
	local temp = os.getenv("TEMP") or "."
	local path = temp .. "\\obs-luke-alert.ps1"
	local escaped = message:gsub("'", "''")

	local script = string.format([=[
$text = '%s'
$title = 'OBS-Luke 提醒'
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OBSLukeNative {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int MessageBox(IntPtr hWnd, string text, string caption, uint type);
}
'@
    [OBSLukeNative]::MessageBox([IntPtr]::Zero, $text, $title, 0x00040000 -bor 0x00010000 -bor 0x00000030) | Out-Null
} catch {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show($text, $title, 'OK', 'Warning') | Out-Null
}
]=], escaped)

	local file = io.open(path, "wb")
	if file == nil then
		if not alert_last_warned then
			alert_last_warned = true
			obs.script_log(obs.LOG_WARNING,
				"Could not write the alert dialog script; source alerts will only be logged")
		end
		return
	end

	file:write("\239\187\191")
	file:write(script)
	file:close()

	local command = string.format(
		'start "" /B powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s"',
		path)
	local ok, result = pcall(os.execute, command)
	if not ok or (result ~= 0 and result ~= true) then
		if not alert_last_warned then
			alert_last_warned = true
			obs.script_log(obs.LOG_WARNING,
				"Failed to show the alert dialog; source alerts will only be logged")
		end
	end
end

local function evaluate_source_entry(entry, now)
	local source_name, location_reason = find_role_source(entry)
	if source_name == nil then
		release_source_entry(entry)
		return false, location_reason, nil
	end

	if entry.source_name ~= source_name then
		release_source_entry(entry)
		entry.source_name = source_name
	elseif entry.source ~= nil and obs_lib.obs_source_removed(entry.source) then
		release_source_entry(entry)
	end

	if location_reason == "hidden" then
		release_source_entry(entry)
		return false, "hidden", nil
	end

	if entry.source == nil then
		local ok, reason = acquire_source_entry(entry, now)
		if not ok then
			return false, reason, nil
		end
	end

	if not obs_lib.obs_source_enabled(entry.source) then
		return false, "disabled", nil
	end

	local warming = entry.activated_tick ~= nil and elapsed_ms(now, entry.activated_tick) < SOURCE_WARMUP_MS

	local width = tonumber(obs_lib.obs_source_get_base_width(entry.source))
	local height = tonumber(obs_lib.obs_source_get_base_height(entry.source))
	if width == nil or height == nil or width == 0 or height == 0 then
		if warming then
			return true, "warming_up", nil
		end
		return false, "no_signal", string.format("%dx%d", width or 0, height or 0)
	end

	local signature = source_snapshot(entry.source, width, height)
	if signature == nil then
		if warming then
			return true, "warming_up", nil
		end
		return false, "capture_error", nil
	end

	if entry.last_signature == nil then
		entry.last_signature = signature
		entry.last_change_tick = now
		entry.last_status_tick = now
		obs.script_log(obs.LOG_INFO, string.format(
			"Source baseline: %s source '%s' (%dx%d)",
			entry.role, entry.source_name, width, height))
	elseif signature ~= entry.last_signature then
		entry.last_signature = signature
		entry.last_change_tick = now
	end

	local unchanged_for = elapsed_ms(now, entry.last_change_tick)
	if entry.last_status_tick == nil or elapsed_ms(now, entry.last_status_tick) >= SOURCE_STATUS_LOG_MS then
		obs.script_log(obs.LOG_INFO, string.format(
			"Source status: %s source '%s', unchanged %.1fs",
			entry.role, entry.source_name, (unchanged_for or 0) / 1000))
		entry.last_status_tick = now
	end

	if warming then
		return true, "warming_up", nil
	end
	if unchanged_for ~= nil and unchanged_for >= source_stale_seconds * 1000 then
		return false, "unchanged", string.format("no change for %.1fs", unchanged_for / 1000)
	end

	return true, "ok", nil
end

local function source_tick(now)
	if not source_monitor then
		return
	end
	if obs_lib == nil or not obs_cdef_ok then
		return
	end
	if active_scene_name == "" or away_scene_name == "" then
		return
	end

	if not source_ready then
		if source_init_retry_tick ~= nil and elapsed_ms(now, source_init_retry_tick) < SOURCE_INIT_RETRY_MS then
			return
		end
		local ok_ensure, ensured = pcall(ensure_source_capture)
		if not ok_ensure or not ensured then
			source_init_retry_tick = now
			if not source_init_warned then
				source_init_warned = true
				local message
				if ok_ensure then
					message = "Source monitoring is enabled but the off-screen capture could not be initialized; retrying in 30 seconds"
				else
					message = "Source monitoring initialization error: " .. tostring(ensured)
				end
				obs.script_log(obs.LOG_WARNING, message)
			end
			return
		end
		source_init_retry_tick = nil
		source_init_warned = false
		obs.script_log(obs.LOG_INFO, "Source monitoring off-screen capture initialized")
	end

	source_countdown = source_countdown - 1
	if source_countdown > 0 then
		return
	end
	source_countdown = source_every

	local new_bad = false

	for _, entry in ipairs(source_entries) do
		local call_ok, healthy, reason, extra = pcall(evaluate_source_entry, entry, now)
		if not call_ok then
			obs.script_log(obs.LOG_WARNING,
				"Source monitoring raised an error, disabling it: " .. tostring(healthy))
			release_all_source_entries()
			source_monitor = false
			return
		end
		if healthy then
			if entry.was_bad and reason == "ok" then
				entry.was_bad = false
				entry.bad_text = nil
				obs.script_log(obs.LOG_INFO, string.format(
					"Source recovered: %s source '%s'%s",
					entry.role, source_display_name(entry), format_source_where(entry)))
			end
			entry.last_state = reason
		else
			entry.bad_text = source_bad_text(entry, reason)
			if entry.last_state ~= reason then
				-- OBS raises its script log window for warnings, so routine
				-- source alerts use info level; the popup is the user alert.
				obs.script_log(obs.LOG_INFO, string.format(
					"Source alert: %s source '%s'%s: %s",
					entry.role, source_display_name(entry), format_source_where(entry),
					source_bad_detail(entry, reason, extra)))
				entry.last_state = reason
			end
			if not entry.was_bad then
				entry.was_bad = true
				new_bad = true
			end
		end
	end

	if new_bad then
		local parts = {}
		for _, entry in ipairs(source_entries) do
			if entry.was_bad and entry.bad_text ~= nil and entry.last_state ~= "warming_up" then
				parts[#parts + 1] = entry.bad_text
			end
		end
		if #parts > 0 then
			show_alert(table.concat(parts, ""))
		end
	end
end

--------------------------------------------------------------------------
-- State machine

local function tick()
	local idle_ms, now = read_idle_ms()
	if idle_ms == nil then
		if not input_error_seen then
			obs.script_log(obs.LOG_WARNING, "GetLastInputInfo failed, automatic switching is not working")
			input_error_seen = true
		end
		return
	end

	-- Screen comparisons run continuously while the script is not in the
	-- away state, so the "screen has been quiet" timer stays fresh at all
	-- times. Only the away state itself stops the comparisons.
	if screen_compare and capture_ready then
		if mode ~= "away" then
			capture_countdown = capture_countdown - 1
			if capture_countdown <= 0 then
				capture_countdown = capture_every

				local hash = nil
				local ok_capture, capture_result = pcall(capture_hash)
				if ok_capture then
					hash = capture_result
				else
					capture_ready = false
					obs.script_log(obs.LOG_WARNING,
						"Screen capture raised an error, screen change detection disabled: " .. tostring(capture_result))
				end

				if hash == nil then
					if capture_ready and not capture_error_seen then
						capture_error_seen = true
						obs.script_log(obs.LOG_WARNING, "Screen capture failed, screen change detection is not working")
					end
				else
					if last_hash ~= nil then
						local distance = hash_distance(last_hash, hash)
						local changed = distance >= hash_threshold
						obs.script_log(obs.LOG_INFO, string.format(
							"Screen compare: distance %d of %d (%s %d)",
							distance, HASH_BITS, changed and ">=" or "<", hash_threshold))

						if changed then
							last_change_tick = now
						end
					else
						obs.script_log(obs.LOG_INFO, "Screen compare: baseline captured")
					end

					last_hash = hash
				end
			end
		else
			-- Re-baseline after leaving the away state.
			last_hash = nil
			capture_countdown = 0
		end
	end

	if last_change_tick == nil then
		last_change_tick = now
	end

	-- Source monitoring runs in every input state, so its popup appears
	-- regardless of which scene is on screen.
	source_tick(now)

	-- Both states are derived from the input idle time; with screen
	-- comparison enabled, a changing screen also postpones the away state.
	local away_idle = idle_ms
	if screen_compare and capture_ready then
		local since_change = (now - last_change_tick) % TICK_WRAP
		if since_change < away_idle then
			away_idle = since_change
		end
	end

	local observed = nil
	if idle_ms < active_seconds * 1000 then
		observed = "active"
	elseif away_idle >= away_seconds * 1000 then
		observed = "away"
	end

	if observed == nil or observed == mode then
		return
	end

	-- The first state observed after loading only arms the state machine,
	-- scenes are switched from the next state change on.
	if mode ~= "unknown" then
		if observed == "active" then
			switch_to_scene(active_scene_name, "active")
		else
			switch_to_scene(away_scene_name, "away")
		end
	end

	mode = observed
end

local function stop_timer()
	if timer_added then
		obs.timer_remove(tick)
		timer_added = false
	end
end

local function start_timer()
	if user32 == nil then
		return
	end

	local interval_ms = math.floor(poll_seconds * 1000 + 0.5)
	if interval_ms < 50 then
		interval_ms = 50
	end

	obs.timer_add(tick, interval_ms)
	timer_added = true
end

local function apply_settings(settings)
	if settings == nil then
		return
	end

	active_scene_name = obs.obs_data_get_string(settings, "active_scene")
	away_scene_name   = obs.obs_data_get_string(settings, "away_scene")
	poll_seconds      = clamp(obs.obs_data_get_double(settings, "poll_seconds"), 0.05, 60)
	active_seconds    = clamp(obs.obs_data_get_double(settings, "active_seconds"), 0.05, 60)
	away_seconds      = clamp(obs.obs_data_get_double(settings, "away_seconds"), 1, 3600)
	screen_compare    = obs.obs_data_get_bool(settings, "screen_compare")
	screen_area       = obs.obs_data_get_string(settings, "screen_area")
	capture_seconds   = clamp(obs.obs_data_get_double(settings, "capture_seconds"), 0.5, 60)
	hash_threshold    = clamp(obs.obs_data_get_int(settings, "hash_threshold"), 1, 64)

	source_monitor       = obs.obs_data_get_bool(settings, "source_monitor")
	source_stale_seconds = clamp(obs.obs_data_get_double(settings, "source_stale_seconds"), 1, 3600)

	capture_every = math.max(1, math.floor(capture_seconds / poll_seconds + 0.5))
	capture_countdown = 0
	last_hash = nil

	source_every = math.max(1, math.floor(SOURCE_COMPARE_SECONDS / poll_seconds + 0.5))
	source_countdown = 0
	source_init_retry_tick = nil
	source_init_warned = false

	if not source_monitor then
		release_all_source_entries()
	elseif #source_entries == 0 then
		build_source_entries()
	end

	if kernel32 ~= nil then
		last_change_tick = tonumber(kernel32.GetTickCount())
	end
end

-- Warns once when the settings combination can prevent or distort detection.
local function check_configuration()
	local function warn(key, active, message)
		if not active then
			config_warnings[key] = nil
		elseif not config_warnings[key] then
			config_warnings[key] = true
			obs.script_log(obs.LOG_WARNING, message)
		end
	end

	warn("interval", poll_seconds >= active_seconds, string.format(
		"Check interval (%.2fs) is not shorter than the activity window (%.2fs); " ..
		"short inputs may be missed, lower the interval or raise the window",
		poll_seconds, active_seconds))

	warn("overlap", active_seconds >= away_seconds, string.format(
		"Activity window (%.2fs) is not smaller than the idle time before away (%.2fs); " ..
		"the away threshold will be effectively the activity window",
		active_seconds, away_seconds))

	warn("capture", screen_compare and not capture_ready,
		"Screen change detection is enabled but screen capture could not be initialized; it will be ignored")

	warn("source_ffi", source_monitor and (obs_lib == nil or not obs_cdef_ok),
		"Source monitoring is enabled but libobs FFI is unavailable; it will be ignored")

	warn("source_scenes", source_monitor and (active_scene_name == "" or away_scene_name == ""),
		"Source monitoring is enabled but the active or away scene is not set; it will be ignored")

	warn("source_timeout", source_monitor and source_stale_seconds < SOURCE_COMPARE_SECONDS,
		string.format(
			"Source timeout (%.1fs) is shorter than the fixed source compare interval (%.0fs); " ..
			"a single unchanged sample can trigger the alert",
			source_stale_seconds, SOURCE_COMPARE_SECONDS))
end

--------------------------------------------------------------------------
-- OBS script callbacks

function script_description()
	return "Switches scenes based on keyboard and mouse activity, with optional screen and source monitoring. Windows only."
end

function script_defaults(settings)
	obs.obs_data_set_default_double(settings, "poll_seconds", 0.2)
	obs.obs_data_set_default_double(settings, "active_seconds", 0.4)
	obs.obs_data_set_default_double(settings, "away_seconds", 10)
	obs.obs_data_set_default_bool(settings, "screen_compare", true)
	obs.obs_data_set_default_string(settings, "screen_area", "primary")
	obs.obs_data_set_default_double(settings, "capture_seconds", 2)
	obs.obs_data_set_default_int(settings, "hash_threshold", 4)

	obs.obs_data_set_default_bool(settings, "source_monitor", false)
	obs.obs_data_set_default_double(settings, "source_stale_seconds", 60)
end

function script_properties()
	local props = obs.obs_properties_create()

	local active_list = obs.obs_properties_add_list(props, "active_scene",
		"Active scene (recent input)", obs.OBS_COMBO_TYPE_EDITABLE, obs.OBS_COMBO_FORMAT_STRING)
	local away_list = obs.obs_properties_add_list(props, "away_scene",
		"Away scene (no input)", obs.OBS_COMBO_TYPE_EDITABLE, obs.OBS_COMBO_FORMAT_STRING)

	local scene_names = obs.obs_frontend_get_scene_names()
	if scene_names ~= nil then
		for _, name in ipairs(scene_names) do
			obs.obs_property_list_add_string(active_list, name, name)
			obs.obs_property_list_add_string(away_list, name, name)
		end
	end

	obs.obs_properties_add_float(props, "poll_seconds", "Check interval (seconds)", 0.05, 60, 0.05)
	obs.obs_properties_add_float(props, "active_seconds", "Activity window (seconds)", 0.05, 60, 0.05)
	obs.obs_properties_add_float(props, "away_seconds", "Idle time before away (seconds)", 1, 3600, 1)

	obs.obs_properties_add_bool(props, "screen_compare", "Screen change detection (prevents the away state)")

	local area_list = obs.obs_properties_add_list(props, "screen_area", "Screen capture area",
		obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)
	obs.obs_property_list_add_string(area_list, "Primary monitor", "primary")
	obs.obs_property_list_add_string(area_list, "All monitors", "all")

	obs.obs_properties_add_float(props, "capture_seconds", "Screen compare interval (seconds)", 0.5, 60, 0.5)
	obs.obs_properties_add_int(props, "hash_threshold", "Screen change threshold (bits of 64)", 1, 64, 1)

	obs.obs_properties_add_text(props, "source_note",
		"Keeps both sources active in the background; the camera LED stays on while monitoring is enabled.",
		obs.OBS_TEXT_INFO)

	obs.obs_properties_add_bool(props, "source_monitor", "Source monitoring (both scenes)")
	obs.obs_properties_add_float(props, "source_stale_seconds", "No-change timeout (seconds)", 1, 3600, 1)

	return props
end

function script_update(settings)
	apply_settings(settings)

	stop_timer()
	start_timer()
	check_configuration()
end

function script_load(settings)
	if ffi == nil then
		obs.script_log(obs.LOG_WARNING, "LuaJIT FFI (require \"ffi\") is not available, script disabled")
		return
	end

	user32   = ffi.load("user32")
	kernel32 = ffi.load("kernel32")
	gdi      = ffi.load("gdi32")

	local ok_obs, obs_module = pcall(ffi.load, "obs")
	if ok_obs then
		obs_lib = obs_module
	else
		local ok_obs_dll, obs_module_dll = pcall(ffi.load, "obs.dll")
		if ok_obs_dll then
			obs_lib = obs_module_dll
		end
	end
	if obs_lib == nil then
		obs.script_log(obs.LOG_WARNING,
			"libobs FFI (obs.dll) could not be loaded; source monitoring is unavailable")
	else
		local required_symbols = {
			"obs_get_source_by_name",
			"obs_source_release",
			"obs_source_enabled",
			"obs_source_get_base_width",
			"obs_source_get_base_height",
			"obs_source_video_render",
			"obs_source_inc_showing",
			"obs_source_dec_showing",
			"obs_source_removed",
			"obs_enter_graphics",
			"obs_leave_graphics",
			"gs_texrender_create",
			"gs_texrender_destroy",
			"gs_texrender_reset",
			"gs_texrender_begin",
			"gs_texrender_end",
			"gs_texrender_get_texture",
			"gs_stagesurface_create",
			"gs_stagesurface_destroy",
			"gs_stage_texture",
			"gs_stagesurface_map",
			"gs_stagesurface_unmap",
			"gs_ortho",
			"gs_clear",
			"gs_blend_state_push",
			"gs_blend_state_pop",
			"gs_blend_function",
		}
		for _, name in ipairs(required_symbols) do
			local ok_symbol = pcall(function()
				return obs_lib[name]
			end)
			if not ok_symbol then
				obs.script_log(obs.LOG_WARNING,
					"libobs FFI is missing '" .. name .. "'; source monitoring is unavailable")
				obs_lib = nil
				break
			end
		end
	end

	last_input_info = ffi.new("LASTINPUTINFO")
	last_input_info.cbSize = ffi.sizeof("LASTINPUTINFO")

	local ok_init, init_result = pcall(init_capture)
	if ok_init then
		capture_ready = init_result
	else
		capture_ready = false
		obs.script_log(obs.LOG_WARNING,
			"Screen capture initialization failed: " .. tostring(init_result))
	end

	apply_settings(settings)

	stop_timer()
	start_timer()
	check_configuration()

	local area_text = screen_area == "all" and "all monitors" or "primary monitor"

	local screen_state = "off"
	if screen_compare and capture_ready then
		screen_state = string.format("on (%s every %.1fs, threshold %d)",
			area_text, capture_seconds, hash_threshold)
	end

	obs.script_log(obs.LOG_INFO, string.format(
		"Activity scene switching started: active='%s', away='%s', interval=%.2fs, window=%.2fs, idle=%.1fs, screen compare=%s",
		active_scene_name, away_scene_name, poll_seconds, active_seconds, away_seconds, screen_state))

	local source_state = "off"
	if source_monitor then
		if obs_lib == nil or not obs_cdef_ok then
			source_state = "on (libobs FFI unavailable)"
		elseif active_scene_name == "" or away_scene_name == "" then
			source_state = "on (active or away scene not set)"
		else
			source_state = string.format(
				"on (active='%s', away='%s', every %.0fs, timeout %.1fs)",
				active_scene_name, away_scene_name, SOURCE_COMPARE_SECONDS,
				source_stale_seconds)
		end
	end
	obs.script_log(obs.LOG_INFO, "Source monitor: " .. source_state)
end

function script_unload()
	stop_timer()
	release_all_source_entries()
	destroy_capture()
	destroy_source_capture()
end
