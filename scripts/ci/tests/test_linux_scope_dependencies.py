import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("scope_dependencies", Path(__file__).parents[1] / "linux_scope_dependencies.py")
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)
D = "Annex/Annex/Companion/Domain/"


class LinuxScopeDependencyTests(unittest.TestCase):
    def scan(self, caller, new, extra=None, include=False, family="sources"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = {D + "Caller.swift": caller, D + "New.swift": new, **(extra or {})}
            for path, source in files.items():
                p = root / path
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(source)
            scope = root / "scripts/ci/linux/scope.json"
            scope.parent.mkdir(parents=True)
            scope.write_text(json.dumps({family: [D + "Caller.swift"] + ([D + "New.swift"] if include else [])}))
            return CHECK.violations(root, [D + "New.swift"])

    def test_new_dependency_names_both_files_and_line(self):
        self.assertEqual(self.scan("import Foundation\nlet work: CompanionStreamWork?", "struct CompanionStreamWork {}"),
                         [(D + "Caller.swift", 2, "CompanionStreamWork", D + "New.swift")])

    def test_added_to_scope_passes(self):
        self.assertEqual(self.scan("let x: Work?", "enum Work {}", include=True), [])

    def test_comments_literals_and_nested_types_are_not_dependencies(self):
        self.assertEqual(self.scan('/* Work /* Work */ */\nlet s = #"Work"#\nlet t = """Work"""',
                                   "struct Work {}"), [])
        self.assertEqual(self.scan("let x: Work?", "struct Outer { struct Work {} }"), [])

    def test_darwin_conditionals_are_deferred_to_compiler(self):
        self.assertEqual(self.scan("#if canImport(Darwin)\nlet x: Work?\n#else\nlet y: Work?\n#endif",
                                   "struct Work {}"), [])

    def test_unconditional_use_after_guard_is_checked(self):
        self.assertEqual(len(self.scan("#if canImport(Darwin)\nimport Darwin\n#endif\nlet x: Work?",
                                       "struct Work {}")), 1)

    def test_ambiguous_names_are_deferred(self):
        self.assertEqual(self.scan("let x: Work?", "struct Work {}",
                                   {D + "Existing.swift": "struct Work {}"}), [])

    def test_transport_and_adapter_callers_are_checked(self):
        for family in ("transport_sources", "adapters"):
            with self.subTest(family=family):
                self.assertEqual(len(self.scan("let x: Work?", "struct Work {}", family=family)), 1)
