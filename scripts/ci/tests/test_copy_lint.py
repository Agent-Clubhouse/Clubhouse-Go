import importlib.util
import pathlib
import unittest
import tempfile

PATH = pathlib.Path(__file__).resolve().parents[1] / 'copy_lint.py'
SPEC = importlib.util.spec_from_file_location('copy_lint', PATH)
COPY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(COPY)


class CopyLintTests(unittest.TestCase):
    def test_interface_copy_rejects_retired_device_words(self):
        source = 'Text("Pair a desktop"); Text("This phone"); Text("Choose a host")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['desktop', 'phone', 'host'])

    def test_current_computer_and_idiom_copy_pass(self):
        source = 'Text("Pair a computer"); Text("This iPad"); Text("This iPhone"); Text("This device")'
        self.assertEqual(COPY.violations(source), [])

    def test_interpolation_keeps_code_identifiers_out_of_copy(self):
        source = r'Text("Pair the desktop named \(host.name) with this phone")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['desktop', 'phone'])

    def test_nested_fallback_inside_interpolation_is_still_copy(self):
        source = r'Text("Reconnect to \(name ?? "desktop")")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['desktop'])

    def test_comments_identifiers_and_wire_keys_are_not_interface_copy(self):
        source = '''// "Desktop"\n/* "phone" /* nested "host" */ */
        let payload = ["machine": "a"]
        let kind = payload["desktop"]
        Text("Connected").accessibilityIdentifier("desktop-picker")
        let image = Image(systemName: "desktopcomputer")
        request.setValue("computer.example", forHTTPHeaderField: "Host")'''
        self.assertEqual(COPY.violations(source), [])

    def test_ternary_copy_is_not_mistaken_for_a_dictionary_key(self):
        source = 'Text(connected ? "Desktop connected" : "Connection unknown")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['Desktop'])

    def test_raw_and_multiline_copy_is_checked(self):
        source = 'Text(#"Pair a desktop"#)\nText("""\nChoose a machine\n""")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['desktop', 'machine'])

    def test_escaped_quotes_do_not_hide_later_copy(self):
        source = r'Text("The \"desktop\" is busy"); Text("Choose a computer")'
        self.assertEqual([x[2] for x in COPY.violations(source)], ['desktop'])

    def test_fixed_labels_cannot_use_wire_key_exemptions(self):
        self.assertEqual([x[2] for x in COPY.violations('Text("Desktop"); Text("host")')], ['Desktop', 'host'])

    def test_wire_role_values_keep_their_protocol_spelling(self):
        source = 'let role = AnnexJSON.string("phone"); guard kind == "desktop" else { return }'
        self.assertEqual(COPY.violations(source), [])

    def test_runtime_preview_models_stay_in_scope(self):
        live = {"CompanionStructuredPreview.swift", "CompanionHTMLPreviewPolicy.swift",
                "CompanionMarkdownBlockPreview.swift", "CompanionMarkdownFilePreview.swift",
                "CompanionPreviewRoot.swift"}
        fixtures = {"CompanionPreviewService.swift", "CompanionAntigravityPreview.swift", "FramebriarShakePreview.swift"}
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            source = root / "Annex/Annex/Companion"
            source.mkdir(parents=True)
            for name in live | fixtures:
                (source / name).write_text('Text("Open it on your desktop")')
            self.assertEqual({p.name for p in COPY.sources(root)}, live)

    def test_usage_descriptions_are_copy_but_bundle_identifiers_are_not(self):
        source = ('INFOPLIST_KEY_NSCameraUsageDescription = "Scan the code shown on your Mac.";'
                  'PRODUCT_BUNDLE_IDENTIFIER = "org.desktop.phone";')
        self.assertEqual([x[2] for x in COPY.usage_description_violations(source)], ["Mac"])

    def test_current_product_copy_uses_the_current_vocabulary(self):
        root = PATH.parents[2]
        remaining = [(str(path.relative_to(root)), word)
                     for path in COPY.sources(root)
                     for _, _, word in COPY.violations(path.read_text())]
        project = root / "Annex/Annex.xcodeproj/project.pbxproj"
        remaining += [(str(project.relative_to(root)), word)
                      for _, _, word in COPY.usage_description_violations(project.read_text())]
        self.assertEqual(remaining, [])

    def test_only_copy_segments_are_reported_beside_wire_keys_and_identifiers(self):
        source = r'Text("Pair desktop \(host.name)").accessibilityIdentifier("desktop-picker"); let v = x["machine"]'
        self.assertEqual([source[a:b] for a, b, _ in COPY.violations(source)], ["desktop"])
