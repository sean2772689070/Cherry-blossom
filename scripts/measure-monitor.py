#!/usr/bin/env python3
"""Measure macOS process CPU time and physical footprint, without attaching a debugger."""
import ctypes
import json
import subprocess
import sys
import time

class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired",
        "resident", "footprint", "start", "exit", "child_user", "child_system",
        "child_idle_wakeups", "child_interrupt_wakeups", "child_pageins", "child_elapsed",
        "read_bytes", "write_bytes")]

pid = int(sys.argv[1]) if len(sys.argv) > 1 else int(subprocess.check_output(["pgrep", "-f", r"^local\.sean\.MiniCare\.monitor(\.[A-Za-z0-9-]+)?$"]).strip())
duration = float(sys.argv[2]) if len(sys.argv) > 2 else 30
lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]
timebase = Timebase()
ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(timebase))
nanoseconds_per_tick = timebase.numer / timebase.denom
def usage():
    result = Usage()
    if lib.proc_pid_rusage(pid, 2, ctypes.byref(result)) != 0:
        raise OSError(ctypes.get_errno(), "proc_pid_rusage")
    return result

start = usage()
started = time.monotonic()
footprints = [start.footprint]
while time.monotonic() - started < duration:
    time.sleep(min(2, duration - (time.monotonic() - started)))
    current = usage()
    footprints.append(current.footprint)
elapsed = time.monotonic() - started
print(json.dumps({
    "pid": pid, "seconds": round(elapsed, 3),
    "cpu_percent_one_core": round((current.user + current.system - start.user - start.system) * nanoseconds_per_tick / 1e9 / elapsed * 100, 4),
    "timebase_numer": timebase.numer, "timebase_denom": timebase.denom,
    "physical_footprint_min_MB": round(min(footprints) / 1e6, 3),
    "physical_footprint_max_MB": round(max(footprints) / 1e6, 3),
    "disk_read_delta": current.read_bytes - start.read_bytes,
    "disk_write_delta": current.write_bytes - start.write_bytes,
    "idle_wakeups_delta": current.idle_wakeups - start.idle_wakeups
}, indent=2))
