"""The merge queue runs the pull request's fast gate on the files past the commit it was queued on."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = (ROOT / ".github/workflows/ci.yml").read_text()


def job(name):
    return WORKFLOW.split(f"\n  {name}:\n", 1)[1]


def step_script(name):
    block = WORKFLOW.split(f"      - name: {name}\n", 1)[1].split("        run: |\n", 1)[1]
    lines = []
    for line in block.splitlines():
        if line and not line.startswith("          "):
            break
        lines.append(line)
    return textwrap.dedent("\n".join(lines)) + "\n"


def condition(name):
    return job(name).split("    runs-on:", 1)[0].split("    if: ", 1)[1].strip()


class MergeGroupPlanTests(unittest.TestCase):
    def plan(self, *commits):
        """Run the base and plan steps in a depth-2 checkout whose queued-on commit is `len(commits)` back."""
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            origin, checkout = work / "origin", work / "checkout"

            def git(*args, cwd=origin):
                return subprocess.check_output(
                    ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                     *args], cwd=cwd, text=True, stderr=subprocess.PIPE).strip()

            def commit(path):
                (origin / path).parent.mkdir(parents=True, exist_ok=True)
                (origin / path).write_text(path)
                git("add", "-A")
                git("commit", "-qm", path)

            origin.mkdir()
            git("init", "-q")
            git("config", "uploadpack.allowAnySHA1InWant", "true")
            commit("README.md")
            commit("docs/before.md")
            base = git("rev-parse", "HEAD")
            for path in commits:
                commit(path)
            git("clone", "-q", "--depth=2", origin.as_uri(), str(checkout), cwd=work)
            (checkout / "scripts").symlink_to(ROOT / "scripts")
            # A merge group has no pull request: any label lookup fails the run.
            (work / "gh").write_text("#!/bin/sh\nexit 1\n")
            (work / "gh").chmod(0o755)
            env = dict(os.environ, PATH=f"{work}{os.pathsep}{os.environ['PATH']}", GITHUB_EVENT_NAME="merge_group",
                       MERGE_BASE_SHA=base, GITHUB_ENV=str(work / "env"), GITHUB_OUTPUT=str(work / "output"),
                       PUSHED_COMMITS="[]")

            def run(script):
                result = subprocess.run(["bash", "-c", script], cwd=checkout, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

            run(step_script("Choose the diff base"))
            env.update(line.split("=", 1) for line in (work / "env").read_text().splitlines())
            self.assertEqual(env["DIFF_BASE"], base)
            run(step_script("Choose lanes and UI shards"))
            changed = (checkout / "changed-files.txt").read_text()
            return dict(line.split("=", 1) for line in (work / "output").read_text().splitlines()), changed

    def test_the_files_come_from_the_whole_group_not_just_its_last_commit(self):
        outputs, changed = self.plan("Annex/Annex/Companion/Domain/CompanionHeaderSpan.swift", "docs/after.md")
        self.assertEqual(sorted(line.split("\t")[1] for line in changed.splitlines()),
                         ["Annex/Annex/Companion/Domain/CompanionHeaderSpan.swift", "docs/after.md"])
        self.assertEqual((outputs["swift"], outputs["app"]), ("true", "true"))
        self.assertNotIn("full", outputs)

    def test_a_docs_only_group_needs_no_mac_lane(self):
        outputs, _ = self.plan("docs/after.md")
        self.assertEqual({outputs[key] for key in ("swift", "app", "unit", "ui", "ipad", "release")}, {"false"})


class MergeGroupGateTests(unittest.TestCase):
    def test_ci_runs_for_merge_groups_and_when_a_pull_request_leaves_draft(self):
        triggers = WORKFLOW.split("\non:\n", 1)[1].split("\nconcurrency:\n", 1)[0]
        self.assertIn("  merge_group:\n    types: [checks_requested]\n", triggers)
        self.assertIn("types: [opened, synchronize, reopened, ready_for_review]", triggers)

    def test_the_merge_queue_takes_no_lane_beyond_the_fast_gate(self):
        for name in ("release-build", "ui-tests", "ipad-tests"):
            self.assertIn("(github.event_name != 'pull_request' && github.event_name != 'merge_group')",
                          condition(name), name)
        self.assertIn("&& github.event_name != 'merge_group' &&", condition("hosted-tests"))
        for name in ("swift-packages", "build"):
            self.assertNotIn("github.event_name", condition(name), name)
        self.assertEqual(condition("ci-result"), "always()")

    def test_hosted_tests_run_on_ready_pull_requests_but_not_drafts(self):
        self.assertIn("(github.event_name != 'pull_request' || !github.event.pull_request.draft"
                      " || needs.changes.outputs.full == 'true')", condition("hosted-tests"))

    def result(self, advisory, **results):
        needs = {name.replace("_", "-"): {"result": value} for name, value in results.items()}
        env = dict(os.environ, RESULTS=json.dumps(needs), ADVISORY=advisory)
        return subprocess.run(["bash", "-c", step_script("Check lane results")], env=env, capture_output=True, text=True)

    def test_failed_hosted_shards_warn_without_failing_where_they_are_advisory(self):
        advisory = self.result("hosted-tests", build="success", hosted_tests="failure")
        self.assertEqual(advisory.returncode, 0, advisory.stdout)
        self.assertIn("::warning::hosted-tests did not pass (failure)", advisory.stdout)
        self.assertEqual(self.result("", build="success", hosted_tests="failure").returncode, 1)

    def test_every_other_failed_lane_still_fails_and_skipped_lanes_pass(self):
        self.assertEqual(self.result("hosted-tests", build="failure", hosted_tests="skipped").returncode, 1)
        self.assertEqual(self.result("hosted-tests", changes="failure", build="skipped").returncode, 1)
        docs = self.result("hosted-tests", changes="success", linux="success", swift_packages="skipped",
                           build="skipped", hosted_tests="skipped")
        self.assertEqual(docs.returncode, 0, docs.stdout)

    def test_hosted_shards_are_advisory_only_for_pull_requests_and_merge_groups_without_ci_full(self):
        self.assertIn("ADVISORY: ${{ (github.event_name == 'pull_request' || github.event_name == 'merge_group')"
                      " && needs.changes.outputs.full != 'true' && 'hosted-tests' || '' }}", job("ci-result"))


if __name__ == "__main__":
    unittest.main()
