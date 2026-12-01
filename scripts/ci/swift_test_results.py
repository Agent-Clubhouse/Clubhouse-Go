"""Swift Testing receipts and historical logs, keyed by target/Suite/function."""
import collections
import math
from pathlib import Path
import re
import xml.etree.ElementTree as ET

from flake_filing import safe_issue_text, swift_testing_selector


def code_only(text):
    return re.sub(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda m: re.sub(r'[^\n]', ' ', m[0]), text)


class SourceIndex:
    """Use declarations to identify free functions; ambiguity remains a visible gap."""
    def __init__(self, root):
        self.methods = collections.defaultdict(set)
        self.functions = collections.defaultdict(set)
        tests = Path(root)/'Tests'
        for target in sorted(tests.iterdir() if tests.is_dir() else []):
            if not target.is_dir() or not target.name.endswith('Tests'):
                continue
            for source in target.rglob('*.swift'):
                self.add(target.name, source.name, source.read_text(errors='replace'))

    def add(self, target, filename, source):
        stack, pending_type, pending_test = [], None, False
        tokens = re.finditer(r'\b(?:struct|class|actor|enum|extension)\s+(?!func\b)([\w.]+)|@Test\b|\bfunc\s+(`?\w+`?)\s*\(|[{}]', code_only(source))
        for match in tokens:
            token = match[0]
            if match[1]:
                pending_type = match[1]
            elif token == '@Test':
                pending_test = True
            elif match[2]:
                if pending_test:
                    function = match[2].strip('`')
                    suite = '.'.join(t for t in stack if t) or None
                    selector = swift_testing_selector(target, function, suite=suite, source_file=filename)
                    self.methods[(target, function)].add(selector)
                    self.functions[function].add(selector)
                pending_test = False
            elif token == '{':
                stack.append(pending_type)
                pending_type = None
            elif token == '}' and stack:
                stack.pop()

    def resolve(self, function, target=None, suite=None):
        function = function.split('(', 1)[0].strip().strip('`')
        if target and suite:
            return swift_testing_selector(target, function, suite=suite)
        choices = self.methods.get((target, function), set()) if target else self.functions.get(function, set())
        return next(iter(choices)) if len(choices) == 1 else None


def row(selector, outcome, seconds, job, source='swift-testing-log', excerpt=''):
    bundle, test = selector.split('/', 1)
    return {'job': job['id'], 'run': job['run_id'], 'bundle': bundle, 'test': test,
            'outcome': outcome, 'seconds': seconds, 'source': source, 'failure_excerpt': safe_issue_text(excerpt)[:8000]}


def xml_results(documents, job, index):
    """One outcome per function/attempt; any failing parameter case keeps it failed."""
    groups = collections.defaultdict(list)
    gaps = []
    for document in documents:
        try:
            root = ET.fromstring(document)
        except ET.ParseError as error:
            raise ValueError('Malformed package XML') from error
        for suite_node in root.iter('testsuite'):
            if 'tests' in suite_node.attrib:
                cases = list(suite_node.iter('testcase'))
                executed = sum(c.find('skipped') is None for c in cases)
                try:
                    complete = int(suite_node.get('tests')) in (len(cases), executed)
                except ValueError:
                    complete = False
                if not complete:
                    gaps.append({'category': 'incomplete_xml_inventory'})
        for case in root.iter('testcase'):
            classname = safe_issue_text(case.get('classname', ''))
            name = safe_issue_text(case.get('name', ''))
            target, _, suite = classname.partition('.')
            try:
                selector = index.resolve(name, target, suite or None) if target else None
                seconds = float(case.get('time', '0'))
                if not math.isfinite(seconds) or seconds < 0:
                    raise ValueError('Invalid duration')
            except (ValueError, TypeError):
                selector = None
            if not selector:
                gaps.append({'category': 'unmapped_xml_case', 'case': classname+'/'+name.split('(',1)[0]})
                continue
            outcome = 'failed' if case.find('failure') is not None or case.find('error') is not None else 'skipped' if case.find('skipped') is not None else 'passed'
            excerpt = '\n'.join((node.get('message', '')+' '+(node.text or '')).strip() for tag in ('failure','error') for node in case.findall(tag))
            groups[selector].append((outcome, seconds, excerpt))
    rows = []
    for selector, cases in groups.items():
        outcome = 'failed' if any(c[0] == 'failed' for c in cases) else 'passed' if any(c[0] == 'passed' for c in cases) else 'skipped'
        rows.append(row(selector, outcome, sum(c[1] for c in cases), job, 'package-xml', '\n'.join(c[2] for c in cases if c[2])))
    if not rows and not gaps:
        gaps.append({'category': 'empty_xml_receipt'})
    return rows, gaps


END = re.compile(r'[✔✘↷➜] Test (.+?) (passed|failed|skipped)(?: after ([\d.]+) seconds)?(?:[ .:]|$)')
START = re.compile(r'◇ Test (.+?) started\.')
FUNCTION = re.compile(r'^([^\W\d]\w*)\(')


def log_results(log, job, index):
    """Read the first package invocation, excluding later constrained-pool probes."""
    rows, gaps, started, ended = [], [], set(), set()
    active = False
    expected, terminal_count = None, 0
    issues, current_issue = collections.defaultdict(list), None
    for line in safe_issue_text(log).splitlines():
        if '◇ Test run started.' in line:
            if active:
                break
            active = True
            continue
        if not active:
            continue
        issue = re.search(r'✘ Test ([^\W\d]\w*)\([^\n]*\) recorded an issue', line)
        if issue:
            current_issue = issue[1]
            issues[current_issue].append(line)
        elif current_issue and '↳ ' in line:
            issues[current_issue].append(line)
        else:
            current_issue = None
        summary = re.search(r'Test run with (\d+) tests?', line)
        if summary:
            expected = int(summary[1])
        start = START.search(line)
        if start and FUNCTION.match(start[1]):
            started.add(FUNCTION.match(start[1])[1])
        match = END.search(line)
        if not match:
            continue
        if match[1].startswith(('case ', 'run ')):
            continue
        terminal_count += 1
        function = FUNCTION.match(match[1])
        if not function:
            # Case-level argument lines are represented by their function's final outcome.
            if not match[1].startswith(('case ', 'run ')):
                gaps.append({'category': 'unmapped_log_case', 'case': match[1].split('(',1)[0]})
            continue
        name = function[1]
        ended.add(name)
        selector = index.resolve(name)
        if selector is None:
            gaps.append({'category': 'unmapped_log_case', 'case': match[1].split('(',1)[0]})
            continue
        rows.append(row(selector, match[2], float(match[3] or 0), job, excerpt='\n'.join(issues[name]+[line]) if match[2] == 'failed' else ''))
    if expected is None:
        gaps.append({'category': 'missing_swift_summary'})
    elif expected != terminal_count:
        gaps.append({'category': 'incomplete_log_inventory', 'expected': expected, 'observed': terminal_count})
    for name in sorted(started-ended):
        gaps.append({'category': 'unfinished_log_case', 'case': name})
    if not rows and not gaps:
        gaps.append({'category': 'no_swift_testing_observations'})
    return rows, gaps
