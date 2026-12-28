#!/usr/bin/env python3
"""Replace the installed Cherry blossom bundle and preserve the rollback copy."""

import ctypes
import datetime
import errno
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path

APP_ID = "local.sean.MiniCare"
FINDER_ID = f"{APP_ID}.Finder"
INSTALLED = Path("/Applications/Cherry blossom.app")
SOURCE = Path(__file__).resolve().parents[1] / "build/Cherry blossom.app"
SUPPORT = Path.home() / "Library/Application Support"
ROLLBACK_ROOT = SUPPORT / "Cherry blossom Rollback"
LSREGISTER = Path(
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
    "LaunchServices.framework/Support/lsregister"
)
PLUGINKIT = "/usr/bin/pluginkit"
FINDER = Path("Contents/PlugIns/CherryFinder.appex")


def run(*args, check=True, capture=False, timeout=60):
    return subprocess.run(
        [str(arg) for arg in args],
        check=check,
        text=True,
        capture_output=capture,
        timeout=timeout,
    )


def executable(app):
    if app.is_symlink() or not app.is_dir():
        raise RuntimeError(f"应用路径不是普通目录 · {app}")
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    name = info["CFBundleExecutable"]
    if Path(name).name != name or info["CFBundleIdentifier"] != APP_ID:
        raise RuntimeError(f"应用标识不匹配 · {app}")
    binary = app / "Contents/MacOS" / name
    if binary.is_symlink() or not binary.is_file():
        raise RuntimeError(f"应用入口无效 · {app}")
    return binary


def process_ids(bundle):
    prefix = str(bundle) + "/"
    lines = run("/bin/ps", "-x", "-o", "pid=,command=", capture=True).stdout.splitlines()
    for line in lines:
        pid, command = line.split(maxsplit=1)
        if command.startswith(prefix):
            yield int(pid)


def copy_support(source, destination):
    def runtime_sockets(directory, names):
        return [name for name in names if (Path(directory) / name).is_socket()]

    shutil.copytree(source, destination, symlinks=True, ignore=runtime_sockets)


def stop_gpui(support):
    try:
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(1)
            connection.connect(str(support / "telemetry.sock"))
            connection.sendall(b"Q")
            with connection.makefile("rb") as response:
                return response.read(2) == b"ok"
    except OSError:
        return False


def wait_for(predicate, seconds, why):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.25)
    raise RuntimeError(why)


def switch(left, right):
    # RENAME_SWAP exchanges both directories atomically on the Applications volume.
    api = ctypes.CDLL(None, use_errno=True)
    rename = api.renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(left), os.fsencode(right), 2) != 0:
        error = ctypes.get_errno() or errno.EIO
        raise OSError(error, os.strerror(error))


def app_request(binary, *args):
    return run(binary, *args, capture=True, timeout=20).stdout.strip()


def plug_in(enable, app, register=True):
    extension = app / FINDER
    if not extension.is_dir():
        return
    if register:
        run(PLUGINKIT, "-a", extension)
    if enable:
        run(PLUGINKIT, "-e", "use", "-i", FINDER_ID)


def register(app):
    run(LSREGISTER, "-f", app)
    for location in [
        "Contents/Library/LoginItems/CherryMonitor.app",
        "Contents/Library/CherryPanel.app",
    ]:
        embedded = app / location
        if embedded.is_dir():
            run(LSREGISTER, "-f", embedded)


def rollback(staged, installed, old_login, old_finder_enabled):
    current = executable(installed)
    run(current, "--unregister-login", check=False)
    if (installed / FINDER).is_dir():
        run(PLUGINKIT, "-r", installed / FINDER, check=False)
    for pid in process_ids(installed):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    run(LSREGISTER, "-u", installed, check=False)
    switch(staged, installed)
    register(installed)
    plug_in(old_finder_enabled, installed)
    if old_login:
        run(executable(installed), "--register-login", check=False)
    run("/usr/bin/open", installed)


def main():
    old = executable(INSTALLED)
    new = executable(SOURCE)
    if new.name != "CherryBlossom" or old.name not in ("CherryNative", "CherryBlossom"):
        raise RuntimeError("找不到兼容的 Cherry blossom 应用")
    old_native = old.name == "CherryNative"
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", SOURCE)
    print(app_request(new, "--preview", "--diagnostics"), flush=True)
    uid = os.getuid()
    if old_native:
        old_status = app_request(old, "--login-status")
        old_login = "已启用登录自启动" in old_status
    else:
        old_login = any(run("/bin/launchctl", "print", f"gui/{uid}/{APP_ID}.monitor{suffix}",
                            check=False, capture=True).returncode == 0 for suffix in ("", ".local"))
    finder_status = run(PLUGINKIT, "-m", "-A", "-i", FINDER_ID, capture=True).stdout
    old_finder = any(line.strip().startswith("+") for line in finder_status.splitlines())
    old_support = SUPPORT / "MiniCare"
    new_support = SUPPORT / "Cherry blossom"

    if not ROLLBACK_ROOT.exists():
        ROLLBACK_ROOT.mkdir(mode=0o700)
    if ROLLBACK_ROOT.is_symlink() or ROLLBACK_ROOT.stat().st_uid != os.getuid() or ROLLBACK_ROOT.stat().st_mode & 0o077:
        raise RuntimeError("回退目录必须为当前用户私有")
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = Path(tempfile.mkdtemp(prefix=f"{stamp}-", dir=ROLLBACK_ROOT))
    staging = Path(tempfile.mkdtemp(prefix=".cherry-install-", dir=INSTALLED.parent))
    staged = staging / INSTALLED.name
    print(f"Rollback bundle and data · {backup}", flush=True)
    interrupted = swapped = preserve_staging = False
    try:
        run("/usr/bin/ditto", SOURCE, staged, timeout=120)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", staged)
        # Copy first so the legacy app can keep serving its menu during preflight.
        run("/usr/bin/ditto", INSTALLED, backup / "Cherry blossom.app", timeout=120)
        if old_support.is_dir():
            run("/usr/bin/ditto", old_support, backup / "MiniCare data", timeout=180)

        had_fan_service = old_native and app_request(old, "--privileged", "FAN STATUS").startswith("OK ")
        interrupted = True
        quit_requested = (
            run(old, "--quit-all", check=False, capture=True, timeout=20).returncode == 0
            if old_native
            else stop_gpui(new_support)
        )
        if quit_requested:
            wait_for(
                lambda: not any(
                    "/CherryMonitor.app/" in run("/bin/ps", "-p", pid, "-o", "comm=", check=False,
                                                    capture=True).stdout
                    for pid in process_ids(INSTALLED)
                ),
                5,
                "菜单栏组件未正常退出",
            )
        if old_login:
            run(old, "--unregister-login")
        if not quit_requested:
            for pid in process_ids(INSTALLED):
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        if (INSTALLED / FINDER).is_dir():
            run(PLUGINKIT, "-r", INSTALLED / FINDER, check=False)
        time.sleep(0.3)
        for pid in process_ids(INSTALLED):
            # The monitor must exit itself so it can restore automatic fan control.
            found = run("/bin/ps", "-p", pid, "-o", "comm=", check=False, capture=True).stdout.strip()
            if found.endswith("/CherryFinder"):
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        wait_for(lambda: not list(process_ids(INSTALLED)), 18, "旧版组件仍在退出")
        if had_fan_service:
            if "mode=auto " not in app_request(old, "--privileged", "FAN STATUS"):
                print(app_request(old, "--privileged", "FAN AUTO"), flush=True)
            wait_for(lambda: "mode=auto " in app_request(old, "--privileged", "FAN STATUS"),
                     22, "旧风扇服务未确认系统自动模式")
        # Capture the last committed WAL records after old workers have stopped.
        if old_support.is_dir():
            run("/usr/bin/ditto", old_support, backup / "MiniCare data", timeout=180)
        if new_support.is_dir():
            copy_support(new_support, backup / "GPUI data before upgrade")
        print(app_request(executable(staged), "--migrate-data"), flush=True)
        run(LSREGISTER, "-u", INSTALLED, check=False)
        switch(staged, INSTALLED)
        swapped = True
        register(INSTALLED)
        current = executable(INSTALLED)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", INSTALLED)
        if old_login:
            print(app_request(current, "--register-login"), flush=True)
        plug_in(old_finder, INSTALLED)
        run("/usr/bin/open", INSTALLED)
        wait_for(lambda: any(
            "CherryMonitor.app/Contents/MacOS/CherryMonitor" in line
            for pid in process_ids(INSTALLED)
            if (line := run("/bin/ps", "-p", pid, "-o", "comm=", check=False, capture=True).stdout)
        ), 18, "新版菜单栏组件没有启动")
        print(f"Installed · {INSTALLED}", flush=True)
    except Exception:
        if swapped:
            preserve_staging = True
            rollback(staged, INSTALLED, old_login, old_finder)
            preserve_staging = False
        elif interrupted:
            plug_in(old_finder, INSTALLED)
            if old_login:
                run(old, "--register-login", check=False)
            run("/usr/bin/open", INSTALLED, check=False)
        raise
    finally:
        if not preserve_staging:
            shutil.rmtree(staging)


if __name__ == "__main__":
    main()
