#+build windows
package main

import win "core:sys/windows"

// SDL gives the title bar the system's theme, which over this dark window can
// be white. Ask DWM for the dark one, on every window of this process. It is
// not asked again, so changing the system theme while Punks runs can turn it
// light until the next start.
dark_title_bar :: proc() -> bool {
	darken :: proc "system" (window: win.HWND, found: win.LPARAM) -> win.BOOL {
		process: win.DWORD
		win.GetWindowThreadProcessId(window, &process)
		if process == win.GetCurrentProcessId() {
			DWMWA_USE_IMMERSIVE_DARK_MODE :: 20
			dark := win.BOOL(true)
			_ = win.DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, size_of(dark))
			// Windows 10 repaints a title bar that is already up only when its
			// activation changes, so show it the other state and back again.
			active := win.WPARAM(win.BOOL(win.GetForegroundWindow() == window))
			win.SendMessageW(window, win.WM_NCACTIVATE, 1-active, 0)
			win.SendMessageW(window, win.WM_NCACTIVATE, active, 0)
			(cast(^bool)uintptr(found))^ = true
		}
		return true
	}
	found := false
	win.EnumWindows(darken, win.LPARAM(uintptr(&found)))
	return found
}
