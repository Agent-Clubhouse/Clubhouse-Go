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
    def scan(self, caller, new, extra=None, include=False, family="sources", caller_root=D, type_root=D, changed_caller=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = {caller_root + "Caller.swift": caller, type_root + "New.swift": new, **(extra or {})}
            for path, source in files.items():
                p = root / path
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(source)
            scope = root / "scripts/ci/linux/scope.json"
            scope.parent.mkdir(parents=True)
            scope.write_text(json.dumps({family: [caller_root + "Caller.swift"] + ([type_root + "New.swift"] if include else [])}))
            return CHECK.violations(root, [] if changed_caller else [type_root + "New.swift"],\n                                    [caller_root + "Caller.swift"] if changed_caller else [type_root + "New.swift"])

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

    def test_modified_scoped_caller_references_existing_unscoped_type_920(self):
        self.assertEqual(self.scan("let choice: CompanionProviderChoice?", "struct CompanionProviderChoice {}",
                                   changed_caller=True),
                         [(D + "Caller.swift", 1, "CompanionProviderChoice", D + "New.swift")])

    def test_real_transport_and_adapter_roots(self):
        for family, prefix in (("adapters", "Annex/Annex/Companion/Adapters/"),
                               ("transport_sources", "Annex/Annex/Transport/")):
            with self.subTest(family=family):
                self.assertEqual(len(self.scan("let x: Work?", "struct Work {}", family=family,
                                               caller_root=prefix, type_root=prefix)), 1)
                self.assertEqual(self.scan("let x: Work?", "struct Work {}",
                                           extra={prefix + "Ambiguous.swift": "struct Work {}"}), [])

    def test_non_swift_change_does_not_read_scope(self):
        self.assertEqual(CHECK.violations(Path("/nonexistent"), [], ["README.md"]), [])

    def test_scope_change_rechecks_existing_dependencies(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / D).mkdir(parents=True)
            (root / D / "Caller.swift").write_text("let x: Work?")
            (root / D / "Existing.swift").write_text("struct Work {}")
            scope = root / CHECK.SCOPE
            scope.parent.mkdir(parents=True)
            scope.write_text(json.dumps({"sources": [D + "Caller.swift"]}))
            self.assertEqual(len(CHECK.violations(root, [], [CHECK.SCOPE])), 1)
