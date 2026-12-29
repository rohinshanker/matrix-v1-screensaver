"""Measure the CPU and memory of Matrix v1 on a three-display Mac.

Usage: measure.py <arm64|x86_64> <check host> <saver bundle> <glyph size> <glow>
       <speed> [none|one]

A fresh test host runs the eight copies the real host was seen to run at its
busiest. Counts the host and only its own WebKit services. Prints one JSON
line. The host is started through `arch`: left to itself, a Python
running under Rosetta would start the host's Intel slice.
"""
import json
import re
import subprocess
import sys
import threading
import time

SETTLE_SECONDS = 6
WINDOW_SECONDS = 20
PROBE_SECONDS = 10  # the longest one command may take
# The host keeps its copies up through the settling, the window and the
# slowest permitted memory probe, so it cannot leave while it is measured.
HOLD_SECONDS = SETTLE_SECONDS + WINDOW_SECONDS + PROBE_SECONDS + 5
# Long enough for the host to launch, hold and exit; a hung one is killed.
WATCHDOG_SECONDS = HOLD_SECONDS + 30


def helpers(services):
    """PIDs of the WebKit services in `launchctl print pid/<host>` output."""
    return sorted(int(pid) for pid in re.findall(
        r"^[ \t]*([1-9]\d*)\s+-\s+com\.apple\.WebKit\.", services, re.MULTILINE))


def cpu_seconds(listing, pids):
    """Total CPU time in `ps -o pid=,time=` output, which must list every PID."""
    seconds = {}
    for pid, clock in re.findall(r"^\s*(\d+)\s+([\d:.]+)\s*$", listing, re.MULTILINE):
        total = 0.0
        for part in clock.split(":"):
            total = total * 60 + float(part)
        seconds[int(pid)] = total
    if sorted(seconds) != sorted(pids):
        raise ValueError("A measured process is missing")
    return sum(seconds.values())


def footprint_bytes(report, pids):
    """Memory in `footprint -f bytes` output, without counting shared pages twice."""
    entries = re.findall(r"\[(\d+)\]:.*?Footprint:\s+(\d+) B", report)
    if sorted(int(pid) for pid, _ in entries) != sorted(pids):
        raise ValueError("Footprint process list mismatch")
    sizes = [int(size) for _, size in entries]
    if min(sizes) <= 0:
        raise ValueError("Empty footprint")
    if len(sizes) == 1:
        return sizes[0]
    summaries = re.findall(r"^Summary Footprint: (\d+) B$", report, re.MULTILINE)
    if len(summaries) != 1 or not max(sizes) <= int(summaries[0]) <= sum(sizes):
        raise ValueError("Invalid footprint summary")
    return int(summaries[0])


def measure(architecture, host, bundle, look, popen=subprocess.Popen,
            run=subprocess.check_output, sleep=time.sleep, clock=time.monotonic,
            timer=threading.Timer, visible="none"):
    """Runs the host's hold mode and returns its steady CPU share and memory."""
    if visible not in ("none", "one"):
        raise ValueError("Invalid visibility mode")

    def ask(*command):
        return run(list(command), text=True, timeout=PROBE_SECONDS)

    command = ["arch", f"-{architecture}", host, bundle, "hold", str(HOLD_SECONDS), *look]
    if visible != "none":
        command.append(visible)
    with popen(command, text=True, stdout=subprocess.PIPE) as child:
        # Reading from a host that hangs would otherwise block for ever.
        watchdog = timer(WATCHDOG_SECONDS, child.kill)
        watchdog.start()
        try:
            if child.stdout.readline().split() != ["started", str(child.pid)]:
                raise ValueError("The host did not start its copies")
            sleep(SETTLE_SECONDS)

            def group():
                return [child.pid] + helpers(ask("launchctl", "print", f"pid/{child.pid}"))

            def sample(pids):
                listing = ask("ps", "-o", "pid=,time=", "-p", ",".join(map(str, pids)))
                return clock(), cpu_seconds(listing, pids)

            pids = group()
            began, before = sample(pids)
            sleep(WINDOW_SECONDS)
            ended, after = sample(pids)
            report = ask("footprint", "--noCategories", "-f", "bytes", *map(str, pids))
            if group() != pids or len(pids) < 2:
                raise ValueError("Missing or changing WebKit processes")
            rates = child.stdout.readline().split()
            if rates[:1] != ["frames_per_second"] or len(rates) < 2:
                raise ValueError("The host did not report its frame rates")
            if child.wait(timeout=10):
                raise ValueError("Host exited abnormally")
        finally:
            watchdog.cancel()
            if child.poll() is None:
                child.kill()
    return {
        "architecture": architecture,
        "visible": visible,
        "look": " ".join(look),
        "processes": len(pids),
        "cpu_cores": round((after - before) / (ended - began), 3),
        "footprint_mb": round(footprint_bytes(report, pids) / 2**20, 1),
        "frames_per_second": [float(rate) for rate in rates[1:]],
    }


if __name__ == "__main__":
    print(json.dumps(measure(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:7],
                             visible=sys.argv[7] if len(sys.argv) > 7 else "none")))
