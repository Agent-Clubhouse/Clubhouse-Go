"""Run the workflow's own test and verify step shells against fake tools (no SDK, no simulator)."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[3]


def step_script(job, step):
    """The `run:` body of a step, with step outputs resolved for a test step that succeeded."""
    workflow = (ROOT / ".github/workflows/ci.yml").read_text()
    block = re.search(rf"\n  {job}:\n(.*?)(?=\n  [\w-]+:\n)", workflow, re.S).group(1)
    body = block.split(f"      - name: {step}\n", 1)[1].split("\n      - ", 1)[0].split("        run: |\n", 1)[1]
    return textwrap.dedent(body).replace("${{ steps.run-tests.outcome }}", "success")


def fake(root, name, body):
    path = root / "bin" / name
    path.parent.mkdir(exist_ok=True)
    path.write_text("#!/bin/bash\n" + body + "\n")
    path.chmod(0o755)


class VerifyStepTests(unittest.TestCase):
    def run_verify(self, job, step, verdict, export, selection):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "TestResults").mkdir()
            fake(root, "python3", '''echo "$1" >> "$CALLS"
            case "$1" in
              *verify-xcresult.py) while [ "$1" != "--tests-json-output" ]; do shift; done; rm -f "$2"
                                   [ "$EXPORT" = 0 ] && echo "{}" > "$2"; exit "$VERDICT";;
              *verify_selection.py) exit "$SELECTION";;
              *) exit 0;;
            esac''')
            env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}", CALLS=str(root / "calls"),
                       VERDICT=str(verdict), EXPORT=str(export), SELECTION=str(selection),
                       TEST_LANE="lane", TEST_SELECTION="-only-testing:ClubhouseGoUITests/Example")
            result = subprocess.run(["bash", "-e", "-c", step_script(job, step)], cwd=root, env=env,
                                    capture_output=True, text=True)
            return result.returncode, (root / "calls").read_text().splitlines()

    def test_selection_runs_after_a_failed_verdict_and_no_failure_is_waived(self):
        for job, step in (("ui-tests", "Verify test results"), ("hosted-tests", "Verify hosted test results"),
                          ("ipad-tests", "Verify iPad test results")):
            for verdict, export, selection in ((0, 0, 0), (7, 0, 0), (0, 0, 1), (7, 0, 1), (0, 1, 0)):
                with self.subTest(job=job, verdict=verdict, export=export, selection=selection):
                    code, calls = self.run_verify(job, step, verdict, export, selection)
                    self.assertEqual(code == 0, not (verdict or export or selection))
                    self.assertEqual("scripts/ci/verify_selection.py" in calls, export == 0)


class TestStepTests(unittest.TestCase):
    def test_the_reporter_or_log_pipe_failing_fails_the_step_but_xcodebuilds_status_does_not(self):
        script = step_script("ui-tests", "Run tests")
        for xcodebuild, reporter, expected in ((65, 0, 0), (0, 3, 1), (0, 0, 0)):
            with self.subTest(xcodebuild=xcodebuild, reporter=reporter), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fake(root, "xcodebuild", f"echo \"Test Case '-[A.B testC]' started.\"; exit {xcodebuild}")
                fake(root, "python3", f"cat > /dev/null; exit {reporter}")
                env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}", TEST_LANE="lane",
                           XCTESTRUN="x", DEST="d")
                result = subprocess.run(["bash", "-e", "-c", script.replace("${{ matrix.selection }}", "")],
                                        cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn(f'"xcodebuild":{xcodebuild}', (root / "TestResults/ui-pipeline-status.json").read_text())


if __name__ == "__main__":
    unittest.main()
