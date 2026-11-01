#!/usr/bin/env python3
"""Finite local monitor soak; 8h checkpoint and 24h final, never writes fan policy."""
import argparse
import ctypes
import datetime
import json
import math
import os
from pathlib import Path
import platform
import socket
import statistics
import subprocess
import time

class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired",
        "resident", "footprint", "start", "exit", "child_user", "child_system",
        "child_idle_wakeups", "child_interrupt_wakeups", "child_pageins", "child_elapsed",
        "read_bytes", "write_bytes")]

class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]

def percentile(values, fraction):
    if not values: return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, math.ceil(len(ordered) * fraction) - 1)]

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--hours', type=float, default=24)
    parser.add_argument('--interval', type=float, default=30)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.hours <= 0 or args.interval <= 0: parser.error('positive duration and interval required')
    args.output.mkdir(parents=True, exist_ok=True)
    os.chmod(args.output, 0o700)
    lock = args.output / 'run.lock'
    import fcntl
    with lock.open('w') as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        lock_file.write(str(os.getpid())); lock_file.flush()
        run(args)

def run(args):
    lib = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    base = Timebase()
    ctypes.CDLL('/usr/lib/libSystem.B.dylib').mach_timebase_info(ctypes.byref(base))
    tick_ns = base.numer / base.denom
    started = time.monotonic()
    deadline = started + args.hours * 3600
    previous = None
    cpu_seconds = cpu_sample_seconds = 0.0
    footprint_times = []
    samples, cpu, footprints, latencies, smc_latencies, wakeups = 0, [], [], [], [], []
    helper_latencies = []
    failures, restarts, stale, service_absent = 0, 0, 0, 0
    first_pid = None
    checkpoints = set()
    frontend_samples = paused_samples = 0
    manifest = {'started': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                'platform': platform.platform(), 'requested_hours': args.hours,
                'interval_seconds': args.interval, 'timebase_numer': base.numer, 'timebase_denom': base.denom,
                'cpu_unit': 'mach absolute ticks converted via host timebase; checked against RUSAGE_SELF',
                'scope': 'Real workload, no generated load. Sleep and user activity can affect samples. No policy writes.',
                'target': 'CPU mean <=0.5% one core; monitor footprint <=50 MB; report p95 and growth separately.'}
    settings_file = Path.home() / 'Library/Application Support/MiniCare/monitor.json'
    manifest['monitor_settings'] = json.loads(settings_file.read_text()) if settings_file.exists() else 'defaults'
    (args.output / 'manifest.json').write_text(json.dumps(manifest, indent=2))
    raw = args.output / 'samples.jsonl'
    def report(done=False):
        elapsed = time.monotonic() - started
        slope = None
        if len(footprints) > 1:
            mean_t = statistics.mean(footprint_times); mean_m = statistics.mean(footprints)
            denominator = sum((t - mean_t) ** 2 for t in footprint_times)
            if denominator: slope = sum((t - mean_t) * (m - mean_m) for t, m in zip(footprint_times, footprints)) / denominator * 3600 / 1e6
        result = {'elapsed_seconds': elapsed, 'complete': done, 'samples': samples,
                  'cpu_one_core_mean_percent': cpu_seconds / cpu_sample_seconds * 100 if cpu_sample_seconds else None,
                  'cpu_one_core_p95_percent': percentile(cpu, .95),
                  'footprint_trend_MB_per_hour': slope,
                  'footprint_peak_MB': max(footprints) / 1e6 if footprints else None,
                  'footprint_change_MB': (footprints[-1] - footprints[0]) / 1e6 if footprints else None,
                  'ipc_p95_ms': percentile(latencies, .95), 'sensor_read_p95_ms': percentile(smc_latencies, .95), 'helper_roundtrip_p95_ms': percentile(helper_latencies, .95),
                  'wakeups_per_second_p95': percentile(wakeups, .95),
                  'failures': failures, 'monitor_pid_changes': restarts, 'stale_snapshots': stale,
                  'service_absent_samples': service_absent, 'frontend_visible_or_running_samples': frontend_samples,
                  'paused_samples': paused_samples}
        temporary = args.output / '.summary.tmp'
        temporary.write_text(json.dumps(result, indent=2)); temporary.replace(args.output / 'summary.json')
        for hour in (8, 24):
            if elapsed >= hour * 3600 and hour not in checkpoints:
                (args.output / f'checkpoint-{hour}h.json').write_text(json.dumps(result, indent=2))
                checkpoints.add(hour)
    with raw.open('a', buffering=1) as stream:
        while time.monotonic() < deadline:
            sample = {'elapsed': time.monotonic() - started}
            try:
                listing = subprocess.check_output(['launchctl', 'list'], text=True, timeout=5)
                candidates = [r.split() for r in listing.splitlines() if 'local.sean.MiniCare.monitor.b5-' in r]
                active = [row for row in candidates if row[0].isdigit()]
                if not active: service_absent += 1; raise RuntimeError('monitor service absent')
                pid = int(active[0][0]); sample['pid'] = pid
                value = Usage()
                if lib.proc_pid_rusage(pid, 2, ctypes.byref(value)) != 0: raise OSError(ctypes.get_errno(), 'rusage')
                now = time.monotonic()
                if first_pid is not None and first_pid != pid: restarts += 1
                first_pid = pid
                if previous and previous[0] == pid and previous[4] == value.start:
                    dt = now - previous[1]
                    delta_cpu = (value.user + value.system - previous[2]) * tick_ns / 1e9
                    cpu_seconds += delta_cpu; cpu_sample_seconds += dt
                    pct = delta_cpu / dt * 100
                    rate = (value.idle_wakeups - previous[3]) / dt
                    cpu.append(pct); wakeups.append(rate)
                    sample.update(cpu=pct, idle_wakeups_per_second=rate)
                previous = (pid, now, value.user + value.system, value.idle_wakeups, value.start)
                footprints.append(value.footprint); footprint_times.append(now - started); sample['footprint'] = value.footprint
                t = time.monotonic()
                with socket.socket(socket.AF_UNIX) as connection:
                    connection.settimeout(2)
                    connection.connect(f'/tmp/minicare-{os.getuid()}/monitor.sock')
                    payload = b''
                    while len(payload) < 131072:
                        chunk = connection.recv(8192)
                        if not chunk: break
                        payload += chunk
                snapshot = json.loads(payload)
                latencies.append((time.monotonic() - t) * 1000)
                age = time.time() - (snapshot['updated'] + 978307200)
                if snapshot.get('monitorPaused'): paused_samples += 1
                elif age > 15: stale += 1
                sample.update(snapshot_age=age, fan_rpm=snapshot.get('fanRPM'), fan_target=snapshot.get('fanTargetRPM'), fan_mode=snapshot.get('fanMode'))
                helper_time = snapshot.get('helperRoundTripMilliseconds')
                sensor_time = snapshot.get('sensorReadMilliseconds')
                if helper_time is not None: helper_latencies.append(helper_time)
                if sensor_time is not None: smc_latencies.append(sensor_time)
                sample.update(helper_ms=helper_time, sensor_ms=sensor_time, fan_control=snapshot.get('fanControlStatus'))
                processes = subprocess.run(['pgrep', '-x', 'MiniCare'], capture_output=True, timeout=5)
                if processes.returncode == 0: frontend_samples += 1
            except Exception as error:
                failures += 1; sample['error'] = str(error)
            samples += 1; stream.write(json.dumps(sample) + '\n'); report()
            time.sleep(max(0, min(args.interval, deadline - time.monotonic())))
    report(done=True)

if __name__ == '__main__': main()
