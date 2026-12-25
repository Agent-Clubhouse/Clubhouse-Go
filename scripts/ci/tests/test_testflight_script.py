"""Tests for scripts/testflight.sh build number generation and floor enforcement."""
import os
import pathlib
import subprocess
import unittest

REPO = pathlib.Path(__file__).resolve().parents[3]
SCRIPT = REPO / "scripts" / "testflight.sh"
DOC = REPO / "docs" / "testflight.md"


class TestflightScriptTests(unittest.TestCase):
    def run_script(self, *args, env_overrides=None):
        env = os.environ.copy()
        env.pop("TESTFLIGHT_VERSION", None)
        env.pop("TESTFLIGHT_DATE_UTC", None)
        env.pop("TESTFLIGHT_LAST_BUILD", None)
        if env_overrides:
            env.update(env_overrides)
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            cwd=REPO,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_bash_syntax_is_valid(self):
        result = subprocess.run(
            ["bash", "-n", str(SCRIPT)],
            cwd=REPO,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_future_date_uses_sequence_01(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0", "TESTFLIGHT_DATE_UTC": "20261224"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2026122401")

    def test_same_day_as_recorded_floor_increments_sequence(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0", "TESTFLIGHT_DATE_UTC": "20261223"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2026122302")

    def test_same_day_sequence_09_increments_to_10(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={
                "TESTFLIGHT_VERSION": "2.0.0",
                "TESTFLIGHT_DATE_UTC": "20261223",
                "TESTFLIGHT_LAST_BUILD": "2026122309",
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2026122310")

    def test_same_day_sequence_overflow_past_99_is_refused(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={
                "TESTFLIGHT_VERSION": "2.0.0",
                "TESTFLIGHT_DATE_UTC": "20261223",
                "TESTFLIGHT_LAST_BUILD": "2026122399",
            },
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("2026122399", result.stderr)
        self.assertIn("overflow", result.stderr.lower())

    def test_clock_behind_recorded_floor_is_refused(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0", "TESTFLIGHT_DATE_UTC": "20261222"},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("2026122201", result.stderr)
        self.assertIn("2026122301", result.stderr)

    def test_explicit_build_higher_than_floor_passes(self):
        result = self.run_script(
            "--print-build-number",
            "--build",
            "2026122305",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2026122305")

        result_eq = self.run_script(
            "--print-build-number",
            "--build=2026122310",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0"},
        )
        self.assertEqual(result_eq.returncode, 0, result_eq.stderr)
        self.assertEqual(result_eq.stdout.strip(), "2026122310")

    def test_explicit_build_equal_or_lower_than_floor_fails(self):
        for value in ("690", "2026122001", "2026122301"):
            with self.subTest(build=value):
                result = self.run_script(
                    "--print-build-number",
                    "--build",
                    value,
                    env_overrides={"TESTFLIGHT_VERSION": "2.0.0"},
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(value, result.stderr)
                self.assertIn("2026122301", result.stderr)

    def test_invalid_build_values_fail(self):
        for value in ("", "0", "-1", "abc", "2026122301a", "2026.12.23", "02026122302"):
            with self.subTest(build=value):
                result = self.run_script(
                    "--print-build-number",
                    "--build",
                    value,
                    env_overrides={"TESTFLIGHT_VERSION": "2.0.0"},
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(result.stderr.strip(), f"expected stderr for {value!r}")

        missing = self.run_script("--print-build-number", "--build")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("--build", missing.stderr)

    def test_env_floor_cannot_lower_recorded_floor(self):
        result = self.run_script(
            "--print-build-number",
            "--build",
            "690",
            env_overrides={"TESTFLIGHT_VERSION": "2.0.0", "TESTFLIGHT_LAST_BUILD": "100"},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("2026122301", result.stderr)

    def test_test_env_vars_rejected_without_print_build_number(self):
        cases = (
            ("TESTFLIGHT_VERSION", "2.1.0"),
            ("TESTFLIGHT_DATE_UTC", "20261224"),
            ("TESTFLIGHT_LAST_BUILD", "2026122399"),
        )
        for name, value in cases:
            with self.subTest(env_var=name):
                result = self.run_script(env_overrides={name: value})
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(name, result.stderr)
                self.assertIn("--print-build-number", result.stderr)

    def test_upload_and_print_build_number_cannot_be_combined(self):
        for args in (
            ("--upload", "--print-build-number"),
            ("--print-build-number", "--upload"),
        ):
            with self.subTest(args=args):
                result = self.run_script(
                    *args,
                    env_overrides={"TESTFLIGHT_VERSION": "2.0.0", "TESTFLIGHT_DATE_UTC": "20261224"},
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("--upload", result.stderr)
                self.assertIn("--print-build-number", result.stderr)

    def test_env_floor_rejects_leading_zeros(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={
                "TESTFLIGHT_VERSION": "2.0.0",
                "TESTFLIGHT_DATE_UTC": "20261223",
                "TESTFLIGHT_LAST_BUILD": "002026122309",
            },
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("TESTFLIGHT_LAST_BUILD", result.stderr)

    def test_new_version_without_floor_starts_at_01(self):
        result = self.run_script(
            "--print-build-number",
            env_overrides={"TESTFLIGHT_VERSION": "2.1.0", "TESTFLIGHT_DATE_UTC": "20261224"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "2026122401")

    def test_docs_document_scheme_and_floor(self):
        text = DOC.read_text(encoding="utf-8")
        self.assertIn("YYYYMMDDNN", text)
        self.assertIn("2026122301", text)
        self.assertIn("--build", text)
        self.assertNotIn("git rev-list --count HEAD", text)


if __name__ == "__main__":
    unittest.main()
