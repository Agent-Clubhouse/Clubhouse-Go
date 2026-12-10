"""The Xcode compilation cache is published by main only, and every user of it names the same entry (#1096)."""
import pathlib
import re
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
            build = step(workflow, "Build for testing")
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", build)
            self.assertIn('COMPILATION_CACHE_CAS_PATH="$GITHUB_WORKSPACE/CompilationCache"', build)


if __name__ == "__main__":
    unittest.main()
