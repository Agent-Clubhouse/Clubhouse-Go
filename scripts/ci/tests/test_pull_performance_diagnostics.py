import contextlib
import importlib.util
import io
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

SCRIPT = Path(__file__).resolve().parents[2] / "pull-performance-diagnostics.py"
SPEC = importlib.util.spec_from_file_location("diagnostics_pull", SCRIPT)
pull = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(pull)


class FakeRunner:
    def __init__(self, *, missing=False, pause=False, full=False):
        self.copies = []
        self.closed = False
        self.missing, self.pause, self.full = missing, pause, full

    def copy(self, source, destination):
        self.copies.append(source)
        if self.missing and source[:2] == (0, 0):
            return False
        destination.write_bytes(b"PRIVATE_RAW_MARKER" if not self.full else bytes(pull.RAW_LIMIT))
        if self.pause:
            print("ready", flush=True)
            time.sleep(60)
        return True

    def close(self):
        self.closed = True


class FakeExporter:
    requests = None
    fail = None

    def __init__(self, executable, raw, artifact):
        self.raw, self.artifact = raw, artifact
        self.calls = []
        type(self).requests = self.calls
        self.closed = False

    def request(self, phase, family=-1, index=-1, present=False):
        self.calls.append((phase, family, index, present))
        if phase == self.fail:
            raise pull.Failure("changedDuringRead")
        for file in self.raw.iterdir():
            if stat.S_IMODE(file.stat().st_mode) != 0o600:
                raise AssertionError("Raw mode must be private")
        if phase == "commit":
            self.artifact.write_bytes(b"SANITIZED_TYPED_DIAGNOSTICS")

    def close(self):
        self.closed = True


def settings(output):
    return SimpleNamespace(simulator=str(uuid.uuid4()), device=None, output=output)


class PullDiagnosticsTests(unittest.TestCase):
    def tearDown(self):
        FakeExporter.fail = None

    def test_explicit_selection_and_device_approval_are_required(self):
        with tempfile.TemporaryDirectory() as directory:
            output = str(Path(directory) / "diagnostics")
            for arguments in (["--output", output], ["--device", uuid.uuid4().hex, "--output", output]):
                with self.assertRaises(pull.Failure):
                    pull.options(arguments)
            value = pull.options(["--simulator", str(uuid.uuid4()), "--output", output])
            self.assertIsNone(value.device)

    def test_device_argv_has_only_fixed_segment_paths_and_no_salt_or_recursion(self):
        value = SimpleNamespace(device=uuid.uuid4().hex, simulator=None)
        runner = pull.CopyRunner(value)
        self.assertEqual(len(pull.SOURCES), 12)
        for source in pull.SOURCES:
            argv = runner.copy_argv(source, Path("private-staging") / source[3])
            self.assertEqual(argv[:5], ["/usr/bin/xcrun", "devicectl", "device", "copy", "from"])
            self.assertEqual(argv[argv.index("--domain-type") + 1], "appDataContainer")
            self.assertEqual(argv[argv.index("--domain-identifier") + 1], pull.BUNDLE)
            selected = argv[argv.index("--source") + 1]
            self.assertTrue(selected.endswith(source[3]))
            self.assertNotIn("salt", selected)
            self.assertNotIn("export", selected)
            self.assertNotIn("--remove-existing-content", argv)

    def test_three_passes_publish_only_transformed_output_and_remove_all_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); stage = root / "stage"; stage.mkdir()
            output = root / "review.diagnostics"
            runner = FakeRunner(full=True)
            pull.perform(settings(output), runner, FakeExporter, stage)
            self.assertEqual(output.read_bytes(), b"SANITIZED_TYPED_DIAGNOSTICS")
            self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
            self.assertEqual(list(stage.iterdir()), [])
            self.assertTrue(runner.closed)
            self.assertEqual(len(runner.copies), 36)
            validations = [request for request in FakeExporter.requests if request[0] == "validate"]
            self.assertEqual(validations[-1][1:3], (0, 0), "Authority is validated last")

    def test_copy_partials_are_removed_before_the_next_copy_even_on_failure(self):
        for outcome in ("success", "missing", "error"):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); stage = root / "stage"; stage.mkdir()
                output = root / "review.diagnostics"
                class PartialRunner(FakeRunner):
                    peak = 0
                    def copy(self, source, destination):
                        self.assert_empty = list(destination.parent.iterdir())
                        if self.assert_empty:
                            raise AssertionError("Copy started with a leftover raw slot")
                        present = super().copy(source, destination)
                        partial = destination.with_name(destination.name + ".partial")
                        partial.write_bytes(bytes(pull.RAW_LIMIT))
                        self.peak = max(self.peak, sum(p.stat().st_size for p in destination.parent.iterdir()))
                        if len(self.copies) == 2:
                            if outcome == "missing": destination.unlink(); return False
                            if outcome == "error": raise pull.Failure("unavailable")
                        return present
                runner = PartialRunner(full=True)
                if outcome == "error":
                    with self.assertRaises(pull.Failure): pull.perform(settings(output), runner, FakeExporter, stage)
                    self.assertFalse(output.exists())
                else:
                    pull.perform(settings(output), runner, FakeExporter, stage)
                    self.assertEqual(len(runner.copies), 36)
                self.assertEqual(runner.peak, pull.RAW_WITH_TOOL_TEMP_LIMIT)
                self.assertEqual(list(stage.iterdir()), [])
                self.assertTrue(runner.closed)

    def test_nonempty_raw_slot_is_rejected_before_invoking_the_copy_tool(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); stage = root / "stage"; stage.mkdir()
            runner = FakeRunner(full=True)
            def exporter(executable, raw, artifact):
                (raw / (pull.SOURCES[0][3] + ".partial")).write_bytes(bytes(pull.RAW_LIMIT))
                return FakeExporter(executable, raw, artifact)
            with self.assertRaises(pull.Failure): pull.perform(settings(root / "output"), runner, exporter, stage)
            self.assertEqual(runner.copies, [])
            self.assertEqual(list(stage.iterdir()), [])
            self.assertFalse((root / "output").exists())

    def test_clear_during_transform_or_before_publication_discards_every_artifact(self):
        for phase in ("transform", "finish_validate", "commit"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); stage = root / "stage"; stage.mkdir()
                output = root / "review.diagnostics"
                FakeExporter.fail = phase
                runner = FakeRunner()
                with self.assertRaises(pull.Failure):
                    pull.perform(settings(output), runner, FakeExporter, stage)
                self.assertEqual(list(stage.iterdir()), [])
                self.assertFalse(output.exists())
                self.assertTrue(runner.closed)

    def test_missing_authority_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); stage = root / "stage"; stage.mkdir()
            output = root / "review.diagnostics"
            with self.assertRaises(pull.Failure):
                pull.perform(settings(output), FakeRunner(missing=True), FakeExporter, stage)
            self.assertFalse(output.exists())
            self.assertEqual(list(stage.iterdir()), [])

    def test_existing_output_is_preserved(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "existing"; output.write_bytes(b"USER_OWNED")
            with self.assertRaises(pull.Failure):
                pull.options(["--simulator", str(uuid.uuid4()), "--output", str(output)])
            self.assertEqual(output.read_bytes(), b"USER_OWNED")

    def test_unexpected_error_and_invalid_arguments_do_not_echo_private_input(self):
        private = "PRIVATE_DEVICE_PATH_TOKEN_MARKER"
        output = io.StringIO()
        with patch.object(pull.signal, "signal"), contextlib.redirect_stderr(output):
            self.assertEqual(pull.main(["--unknown", private]), 1)
            with patch.object(pull, "options", side_effect=RuntimeError(private)):
                self.assertEqual(pull.main([]), 1)
        self.assertNotIn(private, output.getvalue())
        self.assertNotIn("Traceback", output.getvalue())

    @unittest.skipUnless(os.name == "posix", "POSIX signal cleanup")
    def test_sigterm_removes_raw_staging_and_partial_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); stage = root / "stage"; stage.mkdir()
            code = """
import importlib.util, pathlib, signal, sys
spec = importlib.util.spec_from_file_location('pull_tests', sys.argv[1])
module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
module.pull.signal.signal(signal.SIGTERM, module.pull.cancelled)
root = pathlib.Path(sys.argv[2])
try:
 module.pull.perform(module.settings(root/'output'), module.FakeRunner(pause=True), module.FakeExporter, root/'stage')
except module.pull.Failure as error:
 sys.exit(0 if error.code == 'cancelled' else 1)
sys.exit(2)
"""
            child = subprocess.Popen([sys.executable, "-c", code, str(Path(__file__).resolve()), str(root)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                self.assertEqual(child.stdout.readline().strip(), "ready")
                child.send_signal(signal.SIGTERM)
                self.assertEqual(child.wait(timeout=5), 0)
                self.assertEqual(list(stage.iterdir()), [])
                self.assertFalse((root / "output").exists())
            finally:
                if child.poll() is None:
                    child.kill(); child.wait()
                child.stdout.close(); child.stderr.close()


if __name__ == "__main__":
    unittest.main()
