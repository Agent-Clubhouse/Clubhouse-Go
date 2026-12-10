"""The Xcode compilation cache is published by main only, and every user of it names the same entry (#1096)."""
import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]


def step(workflow, name):
    text = (ROOT / ".github/workflows" / workflow).read_text()
    return text.split(f"      - name: {name}\n", 1)[1].split("\n\n", 1)[0]


class CompilationCacheTests(unittest.TestCase):
    def test_only_main_publishes_and_main_never_restores(self):
        self.assertIn("        if: github.ref == 'refs/heads/main'\n", step("ci.yml", "Save Xcode compilation cache"))
        self.assertIn("        if: github.ref != 'refs/heads/main'\n", step("ci.yml", "Restore Xcode compilation cache"))
        self.assertNotIn("actions/cache/save", step("ci-rolling.yml", "Restore Xcode compilation cache"))

    def test_restores_look_for_what_main_saves_and_builds_use_that_directory(self):
        key = lambda text: re.search(r"^          key: (.+)$", text, re.MULTILINE)[1]
        saved = key(step("ci.yml", "Save Xcode compilation cache"))
        for workflow in ("ci.yml", "ci-rolling.yml"):
            restore = step(workflow, "Restore Xcode compilation cache")
            self.assertEqual(key(restore), saved, workflow)
            self.assertIn(f"            {saved.removesuffix('${{ github.sha }}')}", restore)
            self.assertIn("          path: CompilationCache\n", restore)
            self.assertIn("${{ steps.xcode.outputs.build }}-", saved)
            build = step(workflow, "Build for testing")
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build)
            self.assertIn('COMPILATION_CACHE_CAS_PATH="$GITHUB_WORKSPACE/CompilationCache"', build)


    def test_setup_xcode_publishes_the_build_number_the_key_names(self):
        action = (ROOT / ".github/actions/setup-xcode/action.yml").read_text()
        self.assertIn("    value: ${{ steps.select.outputs.build }}\n", action)
        line = next(line.strip() for line in action.splitlines() if 'echo "build=' in line)
        script = "xcodebuild() { printf 'Xcode 26.5\\nBuild version 17F42\\n'; }\n" + line
        with tempfile.TemporaryDirectory() as directory:
            output = pathlib.Path(directory) / "output"
            subprocess.run(["bash", "-c", script], env=dict(os.environ, GITHUB_OUTPUT=str(output)), check=True)
            self.assertEqual(output.read_text(), "build=17F42\n")


if __name__ == "__main__":
    unittest.main()
