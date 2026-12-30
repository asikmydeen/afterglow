#!/usr/bin/env python3
"""Profile the local player using an isolated SQLite library and a temporary audio fixture."""
import argparse
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BENCH = ROOT / "tools/bench"
APP = ROOT / "dist/Afterglow.app/Contents/MacOS/Afterglow"
LINK = "macos/playback.m -framework AVFoundation -framework AudioToolbox -framework Foundation -framework ImageIO -framework CoreGraphics"


def create_fixture(directory, count):
    signal = directory / "signal.wav"
    with wave.open(str(signal), "wb") as wavefile:
        wavefile.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        wavefile.writeframes(bytes(8000 * 2 * 40))
    env = dict(os.environ, KRAIT_PATH=str(ROOT / "src"))
    exe = directory / "benchmark"
    subprocess.run(["krait", "build", str(BENCH / "main.kr"), "--cc-flags", LINK, "-o", exe],
                   cwd=ROOT, env=env, check=True)
    subprocess.run([exe, "create", str(count), directory], cwd=ROOT, check=True)
    database = directory / "library.sqlite3"
    with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
        expected = [(f"Track {i}", str(signal), 40000) for i in range(1, count + 1)]
        actual = db.execute("SELECT title,path,duration FROM tracks ORDER BY id").fetchall()
        if actual != expected or db.execute("PRAGMA foreign_key_check").fetchall():
            raise RuntimeError("The temporary library failed its row-order, media-reference or foreign-key check")
    return exe, database


def native(directory, database, count, snapshot):
    driver = directory / "window-driver"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "AppKit", "-framework",
                    "ApplicationServices", BENCH / "window_driver.m", "-o", driver], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", ROOT / "dist/Afterglow.app"], check=True)
    env = dict(os.environ, KRAIT_UI_TIMES="1")
    env.pop("KRAIT_UI_PLAY", None)
    log_path = directory / "native.log"
    with log_path.open("w") as log:
        process = subprocess.Popen([APP, "--db", database], cwd=ROOT, env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        command = [driver, str(process.pid), APP.resolve()]

        def action(*args, wait=False):
            deadline = time.monotonic() + 15
            while True:
                reply = subprocess.run([*command, *args], capture_output=True, text=True, timeout=15)
                if reply.returncode == 0:
                    return reply.stdout.strip()
                if not wait or reply.returncode != 4 or time.monotonic() >= deadline or process.poll() is not None:
                    raise RuntimeError(f"Native action {args} exited {reply.returncode}. {reply.stderr.strip()}")
                time.sleep(0.15)

        try:
            action("visible", "Play Track 2", wait=True)
            action("has", "Mute", wait=True)
            action("menu", "Mute")
            action("has", "Unmute", wait=True)
            action("has", "Play", wait=True)
            action("menu", "Play")
            action("has", "Pause", wait=True)
            action("scroll", "Play Track 2")
            window = action("visible", f"Play Track {count}", wait=True)
            action("has", "Unmute")
            action("has", "Pause")
            if snapshot:
                snapshot.parent.mkdir(parents=True, exist_ok=True)
                subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", window, snapshot], check=True)
            action("close")
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                pid, status, usage = os.wait4(process.pid, os.WNOHANG)
                if pid:
                    process.returncode = os.waitstatus_to_exitcode(status)
                    if process.returncode:
                        raise RuntimeError("The native app exited with an error")
                    peak_mib = usage.ru_maxrss / 1048576
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("The native window did not close in time")
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    output = log_path.read_text(errors="replace")
    timing = [line for line in output.splitlines() if "frames, from event to drawn" in line]
    if not timing:
        raise RuntimeError(f"No native frame timings received.\n{output}")
    print(f"Verified Track {count} in the visible window after 73 native scroll events during muted playback.")
    print(*timing, sep="\n")
    print(f"Peak native app resident memory: {peak_mib:.1f} MiB")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--headless", action="store_true", help="measure HTTP reads and headless player scrolling")
    parser.add_argument("--smoke", action="store_true", help="run the headless checks with 64 tracks and one sample per operation")
    parser.add_argument("--snapshot", type=Path, help="save the native window after the final-row check")
    args = parser.parse_args()
    headless = args.headless or args.smoke
    if args.snapshot and headless:
        parser.error("--snapshot requires the native window profile")
    if not headless and not APP.is_file():
        parser.error("build Afterglow with ./build-app.sh first")
    count = 64 if args.smoke else 10000
    if not shutil.which("krait"):
        parser.error("krait is required to build the standalone benchmark fixture")
    with tempfile.TemporaryDirectory(prefix="afterglow-bench-") as temporary:
        directory = Path(temporary).resolve()
        executable, database = create_fixture(directory, count)
        if headless:
            subprocess.run([executable, "headless", str(count), directory], cwd=ROOT, check=True)
        else:
            native(directory, database, count, args.snapshot)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
