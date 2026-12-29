#+build windows
package main

import win "core:sys/windows"

private_megabytes :: proc() -> int {
	counters: win.PROCESS_MEMORY_COUNTERS_EX
	counters.cb = size_of(counters)
	if !win.GetProcessMemoryInfo(win.GetCurrentProcess(), cast(^win.PROCESS_MEMORY_COUNTERS)&counters, size_of(counters)) { return 0 }
	return int(counters.PrivateUsage>>20)
}
