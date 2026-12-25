"""Shared readers for `xcresulttool get test-results tests` documents and xcodebuild selection flags.

Everything read here is test output: names stay strings and nothing is evaluated.
"""


def test_cases(tests_json):
    """(bundle, suite, case node) for every test case in the document, in order."""
    def walk(node, bundle, suite):
        kind = node.get("nodeType")
        if kind in ("Unit test bundle", "UI test bundle"):
            bundle = node.get("name")
        elif kind == "Test Suite":
            suite = node.get("name")
        elif kind == "Test Case":
            yield bundle, suite, node
            return
        for child in node.get("children", []):
            yield from walk(child, bundle, suite)

    for node in tests_json.get("testNodes", []):
        yield from walk(node, None, None)


def case_name(node):
    """The case's name as Xcode reports it (`testFoo()`), or the last part of its identifier."""
    return node.get("name") or node.get("nodeIdentifier", "").split("/")[-1]


def method(node):
    return case_name(node).removesuffix("()")


def repetitions(node):
    """The case's attempts; empty when it ran once."""
    return [child for child in node.get("children", []) if child.get("nodeType") == "Repetition"]


def selectors(selection, flag="only"):
    """The values of a selection's `-only-testing:` (or, with flag="skip", `-skip-testing:`) flags, in order."""
    prefix = f"-{flag}-testing:"
    return [word.split(":", 1)[1] for word in selection.split() if word.startswith(prefix)]
