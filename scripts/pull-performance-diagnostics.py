#!/usr/bin/env python3
"""Explicit local diagnostics extraction. No discovery, app launch or upload.

The Swift helper performs strict typed decode and the same fresh identity/time
transform as in-app export. This script only copies fixed ring segment basenames.
Physical-device use requires separate user approval; never infer it from a cable.
"""
import argparse
import json
import os
from pathlib import Path
import re
import resource
import select
import time
import shutil
import signal
import subprocess
import sys
import tempfile

BUNDLE = "com.Agent-Clubhouse.Go"
STAGING_PARENT = Path("/private/tmp")
RAW_LIMIT = 2 * 1024 * 1024
RAW_WITH_TOOL_TEMP_LIMIT = 4 * 1024 * 1024
EXPORT_LIMIT = 32 * 1024 * 1024
SOURCES = tuple((0, index, "LocalPerformance", f"performance-{index}.jsonl") for index in range(4)) + tuple(
    (1, index, "LocalDetailedPerformance", f"timeline-{index}.bin") for index in range(8))
MESSAGES = {
    "invalid_arguments": "Choose one explicit simulator or approved device and an output file.",
    "authorization_required": "Each physical-device pull requires separate user approval.",
    "build_required": "Build the diagnostics export helper before running this script.",
    "unavailable": "Diagnostics could not be read.",
    "changedDuringRead": "Diagnostics changed during capture. Try again.",
    "cancelled": "Diagnostics capture cancelled.",
    "corrupt": "Diagnostics did not pass validation.",
    "unsupportedSchema": "Diagnostics format is not supported.",
    "oversized": "Diagnostics exceeded a fixed safety limit.",
    "mixedGeneration": "Diagnostics changed during Clear. Try again.",
    "tooManyLabels": "Diagnostics exceeded the label limit.",
    "noRecords": "No diagnostics are available.",
    "output_exists": "The output file already exists.",
}


class Failure(Exception):
    def __init__(self, code):
        self.code = code if code in MESSAGES else "unavailable"


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's normal error echoes user arguments, potentially a device ID.
        raise Failure("invalid_arguments")


def options(arguments):
    parser = Parser(description=__doc__)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--simulator", metavar="UUID")
    choice.add_argument("--device", metavar="UDID")
    parser.add_argument("--user-approved-device-pull", action="store_true")
    parser.add_argument("--output", type=Path, required=True, metavar="FILE")
    result = parser.parse_args(arguments)
    if result.device:
        if not result.user_approved_device_pull:
            raise Failure("authorization_required")
        if not re.fullmatch(r"[A-Fa-f0-9-]{8,64}", result.device):
            raise Failure("invalid_arguments")
    elif result.user_approved_device_pull or not re.fullmatch(
            r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", result.simulator):
        raise Failure("invalid_arguments")
    if result.output.exists():
        raise Failure("output_exists")
    return result


def limit_child_file_size():
    resource.setrlimit(resource.RLIMIT_FSIZE, (RAW_LIMIT, RAW_LIMIT))


class CopyRunner:
    def __init__(self, settings):
        self.settings = settings
        self.container = None
        self.child = None

    def copy_argv(self, source, destination):
        _, _, directory, basename = source
        relative = f"Library/Application Support/{directory}/{basename}"
        return ["/usr/bin/xcrun", "devicectl", "device", "copy", "from", "--device", self.settings.device,
                "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                "--source", relative, "--destination", str(destination), "--quiet", "--timeout", "30"]

    def copy(self, source, destination):
        if self.settings.simulator:
            if self.container is None:
                # Captured privately, never printed, persisted or included in output.
                result = subprocess.run(["/usr/bin/xcrun", "simctl", "get_app_container",
                    self.settings.simulator, BUNDLE, "data"], stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30, check=False)
                if result.returncode or len(result.stdout) > 8192:
                    raise Failure("unavailable")
                self.container = Path(os.fsdecode(result.stdout).strip())
            _, _, directory, basename = source
            path = self.container / "Library" / "Application Support" / directory / basename
            if not path.exists():
                return False
            if path.is_symlink() or not path.is_file() or path.stat().st_size > RAW_LIMIT:
                raise Failure("oversized")
            # A single file, never a directory/container/salt copy.
            shutil.copyfile(path, destination)
        else:
            self.child = subprocess.Popen(self.copy_argv(source, destination), stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True,
                preexec_fn=limit_child_file_size)
            try:
                code = self.child.wait(timeout=35)
            finally:
                if self.child.poll() is None:
                    os.killpg(self.child.pid, signal.SIGKILL)
                    self.child.wait()
                self.child = None
            if code:
                if destination.exists():
                    destination.unlink()
                return False
        if destination.is_symlink() or not destination.is_file() or destination.stat().st_size > RAW_LIMIT:
            raise Failure("oversized")
        os.chmod(destination, 0o600)
        return True

    def close(self):
        if self.child is not None and self.child.poll() is None:
            os.killpg(self.child.pid, signal.SIGKILL)
            self.child.wait()
        self.child = None


class TypedExporter:
    def __init__(self, executable, staging, artifact):
        if not executable.is_file():
            raise Failure("build_required")
        self.child = subprocess.Popen([str(executable), "--copy-protocol", "--staging", str(staging),
            "--output", str(artifact)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True)

    def request(self, phase, family=-1, index=-1, present=False):
        command = {"phase": phase, "family": family, "index": index, "present": present}
        try:
            self.child.stdin.write((json.dumps(command, separators=(",", ":")) + "\n").encode())
            self.child.stdin.flush()
            # Bound both time and bytes, including a helper that emits a partial
            # line then hangs. Never echo a malformed or private reply.
            deadline = time.monotonic() + 30
            line = bytearray()
            while not line.endswith(b"\n"):
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([self.child.stdout], [], [], remaining)[0]:
                    raise Failure("unavailable")
                chunk = os.read(self.child.stdout.fileno(), 4097 - len(line))
                if not chunk:
                    raise Failure("unavailable")
                line.extend(chunk)
                if len(line) > 4096 or b"\n" in line[:-1]:
                    raise Failure("corrupt")
            reply = json.loads(line)
            if not isinstance(reply, dict):
                raise Failure("corrupt")
            if reply.get("status") != "ok":
                raise Failure(reply.get("failure"))
        except (BrokenPipeError, ValueError, OSError):
            raise Failure("unavailable") from None

    def close(self):
        if self.child.poll() is None:
            os.killpg(self.child.pid, signal.SIGTERM)
            try:
                self.child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                os.killpg(self.child.pid, signal.SIGKILL)
                self.child.wait()
        self.child.stdin.close()
        self.child.stdout.close()


def perform(settings, runner, exporter_factory=TypedExporter, staging_parent=STAGING_PARENT):
    """One <=2MiB raw slot, three passes, one sanitized private artifact.

    Tests inject a fake runner/protocol. There is no CLI option for raw output,
    alternate source paths, retaining staging or running arbitrary copy commands.
    """
    executable = Path(__file__).resolve().parents[1] / ".build" / "release" / "clubhouse-diagnostics-export"
    previous_umask = os.umask(0o077)
    try:
        with tempfile.TemporaryDirectory(prefix="clubhouse-diagnostics-", dir=staging_parent) as temporary:
            root = Path(temporary); os.chmod(root, 0o700)
            raw = root / "raw"; raw.mkdir(mode=0o700)
            artifact = root / "review.diagnostics"
            exporter = exporter_factory(executable, raw, artifact)
            try:
                for phase in ("scan", "transform", "validate"):
                    # The authoritative segment0 is checked last before commit.
                    sources = SOURCES if phase != "validate" else SOURCES[1:] + SOURCES[:1]
                    for source in sources:
                        family, index, _, basename = source
                        destination = raw / basename
                        partial = raw / (basename + ".partial")
                        try:
                            # A prior owned copy must not leave another 2MiB
                            # temporary alive before this runner starts.
                            if any(raw.iterdir()):
                                raise Failure("corrupt")
                            present = runner.copy(source, destination)
                            if family == 0 and index == 0 and not present:
                                raise Failure("unavailable")
                            files = list(raw.iterdir())
                            if any(p.is_symlink() or not p.is_file() or p.name not in (basename, basename + ".partial") for p in files):
                                raise Failure("corrupt")
                            if sum(p.stat().st_size for p in files) > RAW_WITH_TOOL_TEMP_LIMIT:
                                raise Failure("oversized")
                            exporter.request(phase, family, index, present)
                        finally:
                            for owned in (destination, partial):
                                if owned.exists() or owned.is_symlink():
                                    owned.unlink()
                    exporter.request("finish_" + phase)
                # This is the ownership boundary: final stable-prefix/generation
                # validation succeeded. Clear cannot recall this authorized copy.
                exporter.request("commit")
                if not artifact.is_file() or artifact.is_symlink() or artifact.stat().st_size > EXPORT_LIMIT:
                    raise Failure("oversized")
                # Atomic exclusive publication on the local staging filesystem.
                # A hard link adds no second 32MiB copy and never overwrites an
                # existing user file. Cross-filesystem destinations fail closed.
                os.link(artifact, settings.output, follow_symlinks=False)
            finally:
                exporter.close()
                runner.close()
    finally:
        os.umask(previous_umask)


def cancelled(signum, frame):
    raise Failure("cancelled")


def main(arguments):
    signal.signal(signal.SIGINT, cancelled)
    signal.signal(signal.SIGTERM, cancelled)
    try:
        settings = options(arguments)
        perform(settings, CopyRunner(settings))
    except Failure as error:
        print(MESSAGES[error.code], file=sys.stderr)
        return 1
    except Exception:
        # Do not turn an unexpected runner/decoder exception into a traceback
        # containing a device selector, local path, command or raw tool message.
        print(MESSAGES["unavailable"], file=sys.stderr)
        return 1
    print("Diagnostics copied for local review. Nothing was uploaded.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
