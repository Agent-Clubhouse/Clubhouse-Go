"""Shared pieces of the rolling post-merge lane (#664): test keys, validation, the GitHub CLI and safe Markdown.

Everything that comes from a test run (names, failure messages, logs) or from a pull request (titles, bodies) is
untrusted data. It is validated against fixed patterns before it reaches a command line, passed to subprocesses as an
argument list (never through a shell), and sent to GitHub as a JSON body on stdin.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
CI_DIR = ROOT / "scripts" / "ci"

UI_TARGET, UNIT_TARGET = "ClubhouseGoUITests", "ClubhouseGoTests"
SHA = re.compile(r"^[0-9a-f]{40}$")
# Class or Class/method, as XCTest names them. Nothing else may reach an `-only-testing:` flag.
SELECTOR = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(/[A-Za-z_][A-Za-z0-9_]*)?$")
# A Swift test name as `swift test` prints it, reduced to the identifier used by `--filter`.
SWIFT_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*(/[A-Za-z_][A-Za-z0-9_]*)?$")

# Keys name one breakage subject. They are the dedupe key for filed issues, so they must be stable across runs.
#   ui:<Class/method>      iPhone UI test (XCUITest, retried twice like the gate)
#   hosted:<Class/method>  ClubhouseGoTests in the simulator (no retries)
#   ipad:<Bundle/Class/method>  the iPad lane (reported and filed; not bisected)
#   swift:<name>           a failing test in the transport package's `swift test`
#   lane:<name>            a deterministic lane-level failure with no finer test name (LANES)
#   infra:<job>            a job that produced no usable result (timeout, runner or simulator loss)
LANES = {
    "build-for-testing": "the Debug build for testing",
    "deinit-policy": "the reviewed deinit field-affinity check",
    "release-build": "the Release build",
    "vendor-check": "the vendored Framebriar check against SOURCE.json",
    "swift-test": "`swift test` for the transport package (failed without a parsable test name)",
    "coverage-ratchet": "the coverage ratchet (coverage-baseline.json)",
    "icon-hold": "the icon-hold probe on a constrained cooperative pool",
    "framebriar-tests": "`swift test` for the bundled Framebriar package",
}
KINDS = ("ui", "hosted", "ipad", "swift", "lane", "infra")
# What a bisect probe can re-run. iPad keys need a second simulator family and are left to the next cycle; infra
# keys have nothing to re-run.
BISECTABLE = ("ui", "hosted", "swift", "lane")
# Key in the body of an auto-filed issue, so later runs find it again instead of filing a duplicate. Its namespace
# (`ci-break:`) is distinct from #659's `ci-flake:<sha256>`; both share the `ci-flake-filing` write lock.
MARKER = "<!-- ci-break:{} -->"
MARKER_RE = re.compile(r"<!-- ci-break:([a-z]+:[A-Za-z0-9_./()-]+) -->")


def valid_key(key):
    kind, _, rest = key.partition(":")
    if kind in ("ui", "hosted"):
        return bool(SELECTOR.match(rest)) and "/" in rest
    if kind == "ipad":
        bundle, _, selector = rest.partition("/")
        return bundle in (UI_TARGET, UNIT_TARGET) and bool(SELECTOR.match(selector))
    if kind == "swift":
        return bool(SWIFT_NAME.match(rest))
    if kind == "lane":
        return rest in LANES
    if kind == "infra":
        return bool(re.match(r"^[a-z0-9-]{1,40}$", rest))
    return False


def kind_of(key):
    return key.partition(":")[0]


def require_sha(value, what="commit"):
    if not SHA.match(value or ""):
        raise SystemExit(f"Not a full commit SHA for {what}: {value!r}")
    return value


def load_json(path, default=None):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def write_json(path, data):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text(json.dumps(data, indent=1, sort_keys=True) + "\n")


def set_output(name, value):
    """Append name=value to $GITHUB_OUTPUT (or print it when run by hand). Values are single-line JSON or words."""
    text = value if isinstance(value, str) else json.dumps(value, separators=(",", ":"), sort_keys=True)
    if "\n" in text:
        raise ValueError(f"output {name} must be one line")
    target = os.environ.get("GITHUB_OUTPUT")
    if target:
        with open(target, "a") as handle:
            handle.write(f"{name}={text}\n")
    else:
        print(f"{name}={text}")


def summary(lines):
    target = os.environ.get("GITHUB_STEP_SUMMARY")
    text = "\n".join(lines) + "\n"
    if target:
        with open(target, "a") as handle:
            handle.write(text)
    else:
        sys.stderr.write(text)


def git(*args, cwd=ROOT):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout


class GitHub:
    """The `gh` CLI with GH_TOKEN from the job. Bodies travel as JSON on stdin, never on a command line."""

    def __init__(self, repo):
        if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", repo or ""):
            raise SystemExit(f"Bad repository name: {repo!r}")
        self.repo = repo

    def api(self, path, method="GET", body=None, paginate=False):
        args = ["gh", "api", "-X", method, "-H", "Accept: application/vnd.github+json"]
        if paginate:
            args += ["--paginate", "--slurp"]
        args.append(path)
        if body is not None:
            args += ["--input", "-"]
        result = subprocess.run(args, input=json.dumps(body) if body is not None else None,
                                capture_output=True, text=True)
        if result.returncode != 0:
            raise GitHubError(path, result.stderr.strip()[:500])
        if not result.stdout.strip():
            return None
        data = json.loads(result.stdout)
        if paginate:
            merged = []
            for page in data:
                merged.extend(page if isinstance(page, list) else page.get("workflow_runs", page.get("artifacts", [])))
            return merged
        return data

    def download_artifact(self, run_id, name, directory):
        subprocess.run(["gh", "run", "download", str(int(run_id)), "-R", self.repo, "-n", name, "-D", str(directory)],
                       check=True, capture_output=True, text=True)


class GitHubError(Exception):
    def __init__(self, path, detail):
        super().__init__(f"{path}: {detail}")
        self.detail = detail


def neutralize(text, limit=1500):
    """Untrusted text for an issue body: bounded, no @mentions or #references that notify, no HTML comments that
    could forge a dedupe marker."""
    text = (text or "")[:limit]
    text = text.replace("<!--", "<​!--").replace("-->", "--​>")
    text = re.sub(r"@(?=[A-Za-z0-9])", "@​", text)
    text = re.sub(r"#(?=\d)", "#​", text)
    return text


def code_block(text, limit=1500):
    """A fenced block that untrusted text can't close early."""
    text = neutralize(text, limit)
    fence = "`" * max(3, max((len(run) for run in re.findall(r"`+", text)), default=0) + 1)
    return f"{fence}text\n{text}\n{fence}"


def inline(text, limit=200):
    """Untrusted text in an inline code span (titles, names)."""
    text = neutralize(text, limit).replace("\n", " ").replace("`", "'")
    return f"`{text}`"
