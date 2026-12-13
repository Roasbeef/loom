"""Check scripts/gleam_js_test.sh: a JavaScript suite is green only when it finished.

`gleam test --target javascript` exits 0 when its runtime dies from a signal,
so the wrapper also requires gleeunit's closing summary. A fake `gleam` on PATH
plays each outcome: it prints what the real one would and exits with the
status the real one would, so the wrapper is judged on the same two signals
it reads in a lane.
"""
from pathlib import Path
import os
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
WRAPPER = ROOT / "scripts/gleam_js_test.sh"


def run_with_fake_gleam(body):
    """Runs the wrapper with a fake `gleam` whose shell body is `body`."""
    with tempfile.TemporaryDirectory() as temporary:
        bin_dir = Path(temporary)
        fake = bin_dir / "gleam"
        fake.write_text("#!/usr/bin/env bash\n" + body + "\n")
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)

        # Only the fake directory and the system tools are on PATH, so no real
        # gleam on the developer's machine can answer instead.
        env = {
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "HOME": temporary,
            "TMPDIR": temporary,
        }
        return subprocess.run(
            ["bash", str(WRAPPER), "node"],
            cwd=temporary,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )


class GleamJsTestTest(unittest.TestCase):
    def test_a_finished_suite_is_green_and_its_output_still_streams(self):
        done = run_with_fake_gleam(
            "echo '....'; printf '\\n\\033[32m12 passed, no failures\\033[39m\\n'"
        )

        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("12 passed, no failures", done.stdout)

    def test_a_runtime_that_crashed_is_red_though_gleam_exited_zero(self):
        # What gleam 1.19 does when Node exhausts its heap: the crash goes to
        # standard error, no summary is printed, and the exit status is 0.
        done = run_with_fake_gleam(
            "echo '...'; echo 'FATAL ERROR: JavaScript heap out of memory' >&2; exit 0"
        )

        self.assertEqual(done.returncode, 1)
        self.assertIn("never printed its summary", done.stderr)

    def test_a_failing_suite_keeps_its_own_status(self):
        done = run_with_fake_gleam(
            "printf '\\n3 passed, 1 failures\\n'; exit 1"
        )

        self.assertEqual(done.returncode, 1)
        self.assertNotIn("never printed its summary", done.stderr)

    def test_a_non_zero_exit_wins_over_a_printed_summary(self):
        done = run_with_fake_gleam(
            "printf '\\n12 passed, no failures\\n'; exit 3"
        )

        self.assertEqual(done.returncode, 3)

    def test_a_summary_on_standard_error_does_not_count(self):
        # gleeunit prints its summary to standard output; a line elsewhere is
        # not the end of its main.
        done = run_with_fake_gleam(
            "printf '\\n12 passed, no failures\\n' >&2; exit 0"
        )

        self.assertEqual(done.returncode, 1)


if __name__ == "__main__":
    unittest.main()
