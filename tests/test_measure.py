"""Tests for measure.py with recorded command output and a fake host."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import measure  # noqa: E402

SERVICES = """
	services = {
		   34512      -   	com.apple.WebKit.WebContent.A1
		       0      -   	com.apple.WebKit.Networking.B2
		   34510      -   	com.apple.WebKit.GPU.C3
		   34999      -   	com.apple.other.service
	}
"""
FOOTPRINT = """
check [100]: 64-bit    Footprint: 50000000 B (16384 bytes per page)
com.apple.WebKit.GPU [34510]: 64-bit    Footprint: 300000000 B
com.apple.WebKit.WebContent [34512]: 64-bit    Footprint: 100000000 B
Summary Footprint: 419430400 B
"""


class FakeHost:
    """Stands in for the check host process."""

    def __init__(self, lines, pid=100, exit_code=0, exits=True, hangs=False):
        self.pid = pid
        self.lines = list(lines)
        self.exit_code = exit_code
        self.exits = exits
        self.hangs = hangs
        self.killed = False
        self.watchdog = None
        self.stdout = self

    def readline(self):
        if self.lines:
            return self.lines.pop(0)
        # A hung host blocks the reader until its watchdog kills it.
        if self.hangs:
            assert self.watchdog and self.watchdog.started, "The read would block for ever"
            self.watchdog.action()
        return ""

    def wait(self, timeout):
        self.done = True
        return self.exit_code

    def poll(self):
        return 0 if self.exits and getattr(self, "done", False) else None

    def kill(self):
        self.killed = True

    def __enter__(self):
        return self

    def __exit__(self, *error):
        return False


class FakeTimer:
    """Stands in for the watchdog timer."""

    def __init__(self, seconds, action):
        self.seconds = seconds
        self.action = action
        self.started = False
        self.cancelled = False

    def start(self):
        self.started = True

    def cancel(self):
        self.cancelled = True


class Recorder:
    """Fakes the clock and the commands measure() runs.

    The host leaves when its hold ends, taking its WebKit services with it.
    `footprint_seconds` is how long the memory probe takes.
    """

    def __init__(self, host, services=(SERVICES, SERVICES), footprint=FOOTPRINT,
                 footprint_seconds=0.0):
        self.host = host
        self.now = 0.0
        self.footprint_seconds = footprint_seconds
        self.commands = []
        self.timeouts = []
        self.services = list(services)
        self.footprint = footprint
        self.cpu = iter(["  100 0:01.00\n34510 0:02.00\n34512 1:00.00\n",
                         "  100 0:01.50\n34510 0:04.00\n34512 1:01.50\n"])

    def popen(self, command, **options):
        self.launch = command
        self.hold = float(command[command.index("hold") + 1])
        return self.host

    def timer(self, seconds, action):
        self.host.watchdog = FakeTimer(seconds, action)
        return self.host.watchdog

    def run(self, command, timeout, **options):
        self.commands.append(command)
        self.timeouts.append(timeout)
        if command[0] == "launchctl":
            services = self.services.pop(0)
            return services if self.now < self.hold else "none"
        if command[0] == "ps":
            return next(self.cpu)
        self.now += self.footprint_seconds
        return self.footprint

    def sleep(self, seconds):
        self.now += seconds

    def measure(self, visible="none"):
        return measure.measure("arm64", "check", "Matrix v1.saver", ["34", "100", "100"],
                               popen=self.popen, run=self.run, sleep=self.sleep,
                               clock=lambda: self.now, timer=self.timer, visible=visible)


class ParserTest(unittest.TestCase):
    def test_helpers_lists_running_webkit_services(self):
        self.assertEqual(measure.helpers(SERVICES), [34510, 34512])
        self.assertEqual(measure.helpers("no services"), [])

    def test_cpu_seconds_adds_every_process(self):
        self.assertEqual(measure.cpu_seconds("  7 0:01.50\n 12 2:03.25\n", [12, 7]), 124.75)
        self.assertEqual(measure.cpu_seconds("9 1:00:00.00\n", [9]), 3600)
        with self.assertRaisesRegex(ValueError, "missing"):
            measure.cpu_seconds("  7 0:01.50\n", [7, 12])

    def test_footprint_uses_the_group_summary(self):
        self.assertEqual(measure.footprint_bytes(FOOTPRINT, [100, 34510, 34512]), 419430400)
        self.assertEqual(measure.footprint_bytes("check [5]: Footprint: 42 B\n", [5]), 42)

    def test_footprint_rejects_incomplete_reports(self):
        with self.assertRaisesRegex(ValueError, "mismatch"):
            measure.footprint_bytes(FOOTPRINT, [100, 34510])
        with self.assertRaisesRegex(ValueError, "Empty"):
            measure.footprint_bytes("a [5]: Footprint: 0 B\n", [5])
        for summary in ["", "Summary Footprint: 9 B\n", "Summary Footprint: 99 B\n",
                        "Summary Footprint: 50 B\nSummary Footprint: 50 B\n"]:
            report = "a [5]: Footprint: 40 B\nb [6]: Footprint: 20 B\n" + summary
            with self.assertRaisesRegex(ValueError, "summary"):
                measure.footprint_bytes(report, [5, 6])


class MeasureTest(unittest.TestCase):
    LINES = ["started 100\n", "frames_per_second 9.98 9.97 9.99 10.0\n"]

    def test_reports_steady_cpu_memory_and_frame_rates(self):
        recorder = Recorder(FakeHost(self.LINES))
        self.assertEqual(recorder.measure(), {
            "architecture": "arm64", "visible": "none", "look": "34 100 100", "processes": 3, "cpu_cores": 0.2,
            "footprint_mb": 400.0, "frames_per_second": [9.98, 9.97, 9.99, 10.0],
        })
        self.assertEqual(recorder.launch, ["arch", "-arm64", "check", "Matrix v1.saver", "hold",
                                           "41", "34", "100", "100"])
        self.assertEqual(recorder.commands[1], ["ps", "-o", "pid=,time=", "-p", "100,34510,34512"])
        self.assertEqual(recorder.commands[3][-3:], ["100", "34510", "34512"])
        self.assertEqual(recorder.now, measure.SETTLE_SECONDS + measure.WINDOW_SECONDS)
        self.assertEqual(recorder.timeouts, [measure.PROBE_SECONDS] * 5)
        watchdog = recorder.host.watchdog
        self.assertEqual(watchdog.seconds, 71)
        self.assertTrue(watchdog.started and watchdog.cancelled)
        self.assertFalse(recorder.host.killed)

    def test_visibility_mode(self):
        recorder = Recorder(FakeHost(self.LINES))
        self.assertEqual(recorder.measure(visible="one")["visible"], "one")
        self.assertEqual(recorder.launch[-1], "one")
        with self.assertRaisesRegex(ValueError, "visibility mode"):
            recorder.measure(visible="invalid")

    def test_the_host_outlasts_the_slowest_memory_probe(self):
        slow = measure.PROBE_SECONDS - 0.1
        recorder = Recorder(FakeHost(self.LINES), footprint_seconds=slow)
        self.assertEqual(recorder.measure()["processes"], 3)
        # One that left during the probe would have lost its WebKit services.
        recorder = Recorder(FakeHost(self.LINES, exits=False), footprint_seconds=slow + 6)
        with self.assertRaisesRegex(ValueError, "changing WebKit"):
            recorder.measure()

    def test_kills_a_host_that_hangs(self):
        for lines, message in [([], "did not start"), (self.LINES[:1], "frame rates")]:
            recorder = Recorder(FakeHost(lines, exits=False, hangs=True))
            with self.assertRaisesRegex(ValueError, message):
                recorder.measure()
            self.assertTrue(recorder.host.killed and recorder.host.watchdog.cancelled)

    def test_stops_a_host_that_fails(self):
        cases = {
            "did not start": Recorder(FakeHost(["FAILED\n"], exits=False)),
            "changing WebKit": Recorder(FakeHost(self.LINES, exits=False),
                                        services=(SERVICES, "none")),
            "Missing or changing": Recorder(FakeHost(self.LINES, exits=False),
                                            services=("none", "none")),
            "frame rates": Recorder(FakeHost(self.LINES[:1], exits=False)),
            "report its frame": Recorder(FakeHost(["started 100\n", "frames_per_second\n"],
                                                  exits=False)),
            "abnormally": Recorder(FakeHost(self.LINES, exit_code=1)),
        }
        for message, recorder in cases.items():
            if message == "Missing or changing":
                recorder.cpu = iter(["100 0:01.00\n", "100 0:01.50\n"])
                recorder.footprint = "check [100]: Footprint: 5 B\n"
            with self.assertRaisesRegex(ValueError, message):
                recorder.measure()
            self.assertEqual(recorder.host.killed, not recorder.host.exits)
            self.assertTrue(recorder.host.watchdog.cancelled)


if __name__ == "__main__":
    unittest.main()
