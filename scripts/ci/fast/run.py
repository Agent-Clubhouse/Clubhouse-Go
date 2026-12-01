#!/usr/bin/env python3
"""One owned simulator, one Mac job; verdict and inventory remain independent."""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import time

from plan import ROOT, module, inventory


def now():
    return datetime.now(timezone.utc).isoformat()


def inventory_issues(manifest, tests, root=ROOT):
    verifier = module(root/'scripts/ci/verify_selection.py', 'fast_verify')
    suites, _ = inventory(root)
    xctest_selection = [s for s in manifest['selection'] if not suites['/'.join(s.split(':',1)[1].split('/')[:2])]['swift_testing']]
    issues = verifier.problems(' '.join(xctest_selection), tests, root)
    cases = []
    def walk(n, bundle=None):
        if n.get('nodeType', '').endswith('test bundle'):
            bundle = n.get('name')
        if n.get('nodeType') == 'Test Case':
            cases.append((bundle, n.get('nodeIdentifier',''), n.get('result')))
        for child in n.get('children',[]):
            walk(child, bundle)
    for n in tests.get('testNodes', []):
        walk(n)
    # Existing verifier handles XCTest. Swift Testing identities also need
    # complete method accounting; display labels cannot replace nodeIdentifier.
    for row in manifest['selected']:
        bundle, suite, *_ = row['selector'].split('/')
        for method in row['methods']:
            actual = [r for b, identity, r in cases if b == bundle and re.match(re.escape(suite+'/'+method)+r'\(', identity)]
            if not actual:
                issues.append(f'{bundle}/{suite}/{method}: no original terminal')
            elif all(r == 'Skipped' for r in actual):
                # Honor only existing documented XCTest skip guards. Swift
                # Testing skips need explicit support before that scope grows.
                expected = verifier.declared(root, bundle, suite) or {}
                if not expected.get(method, False):
                    issues.append(f'{bundle}/{suite}/{method}: no executed terminal')
    return sorted(set(issues))


def verdict_ok(build, test, verifier, export, issues):
    # Exit65 exception matches existing xcresult-based policy; arbitrary tool
    # failures are not converted to success by a passing bundle.
    return build == 0 and test in (0,65) and verifier == 0 and export == 0 and not issues


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', default='fast-results/manifest.json')
    args = parser.parse_args()
    out = ROOT/'fast-results'; out.mkdir(exist_ok=True)
    report = {'advisory':True, 'start':now(), 'commands':[], 'passed':False}
    simulator, boot, boot_log = None, None, None

    def save():
        (out/'execution.json').write_text(json.dumps(report,indent=2)+'\n')

    def call(name, command):
        start = time.monotonic()
        row = {'name':name, 'argv':command, 'start':now()}
        with (out/(name+'.log')).open('w') as stream:
            process = subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
            for line in process.stdout:
                print(line, end='', flush=True)
                stream.write(line); stream.flush()
            code = process.wait()
            process.stdout.close()
        row.update(exit_code=code, end=now(), seconds=round(time.monotonic()-start,3))
        report['commands'].append(row); save()
        return code

    def required(name, command):
        code = call(name, command)
        if code:
            raise RuntimeError(f'{name} failed with exit {code}')

    try:
        manifest = json.loads((ROOT/args.manifest).read_text())
        report['checkout_sha'] = manifest['checkout_sha']; save()
        runtimes = json.loads(subprocess.check_output(['xcrun','simctl','list','runtimes','-j']))['runtimes']
        available = [r for r in runtimes if r.get('isAvailable') and r.get('name','').startswith('iOS')]
        runtime = max(available, key=lambda r:tuple(int(n) for n in r['version'].split('.')))['identifier']
        types = json.loads(subprocess.check_output(['xcrun','simctl','list','devicetypes','-j']))['devicetypes']
        device = next(t['identifier'] for t in types if t['name']=='iPhone 17 Pro')
        simulator = subprocess.check_output(['xcrun','simctl','create','CI Fast '+os.environ.get('GITHUB_RUN_ID','local'),device,runtime], text=True).strip()
        if not re.fullmatch(r'[0-9A-Fa-f-]{36}', simulator):
            raise RuntimeError('Invalid owned simulator identifier')
        (out/'simulator-id').write_text(simulator+'\n')
        report.update(simulator=simulator, runtime=runtime); save()
        required('boot-start',['xcrun','simctl','boot',simulator])
        # Supported bootstatus during generic compilation; keyboard write stays
        # serial after readiness. Both must succeed before tests can begin.
        boot_start = time.monotonic(); boot_log = (out/'boot-readiness.log').open('w')
        boot = subprocess.Popen(['xcrun','simctl','bootstatus',simulator,'-b'],stdout=boot_log,stderr=subprocess.STDOUT)
        build = call('build',['xcodebuild','build-for-testing','-project','Annex/Annex.xcodeproj','-scheme','ClubhouseGo',
                              '-destination','generic/platform=iOS Simulator','-derivedDataPath','FastDerivedData',
                              '-clonedSourcePackagesDirPath','FastSourcePackages','ARCHS=arm64','CODE_SIGNING_ALLOWED=NO',
                              'ASSETCATALOG_COMPILER_SKIP_MIGRATION_CHECK=YES','-quiet'])
        ready = boot.wait(timeout=300); boot_log.close()
        report['boot_readiness']={'exit_code':ready,'elapsed_seconds':round(time.monotonic()-boot_start,3), 'overlaps_build':True}
        save()
        if build or ready:
            raise RuntimeError(f'Build/readiness failed ({build}/{ready}); no tests run')
        required('keyboard',['xcrun','simctl','spawn',simulator,'defaults','write','com.apple.keyboard.preferences','DidShowContinuousPathIntroduction','-bool','YES'])
        required('deinit-controls',['python3','-m','unittest','discover','-s','scripts/deinit/tests'])
        required('deinit-policy',['python3','scripts/check-isolated-deinits.py','FastDerivedData/Build/Products/Debug-iphonesimulator/ClubhouseGo.app/ClubhouseGo.debug.dylib'])
        products = list((ROOT/'FastDerivedData/Build/Products').glob('*.xctestrun'))
        if len(products) != 1:
            raise RuntimeError(f'Expected one fresh xctestrun; found {len(products)}')
        test = call('tests',['xcodebuild','test-without-building','-xctestrun',str(products[0]),
                             '-destination','platform=iOS Simulator,id='+simulator,
                             *manifest['selection'],'-parallel-testing-enabled','NO','-test-timeouts-enabled','YES',
                             '-default-test-execution-time-allowance','120','-resultBundlePath','fast-results/Fast.xcresult'])
        verify = call('verdict',['python3','scripts/verify-xcresult.py','fast-results/Fast.xcresult','Fast Mac advisory',
                                '--no-retries-in','ClubhouseGoTests','--no-retries-in','ClubhouseGoUITests'])
        # Always export/check inventory even when the assertion verdict is red.
        details = out/'tests.json'
        with details.open('w') as stream:
            exported = subprocess.run(['xcrun','xcresulttool','get','test-results','tests','--path',str(out/'Fast.xcresult')],stdout=stream).returncode
        issues = inventory_issues(manifest, json.loads(details.read_text()), ROOT) if exported == 0 else ['Test details export failed']
        (out/'inventory.json').write_text(json.dumps({'issues':issues,'expected':manifest['selected']},indent=2)+'\n')
        report.update(test_exit=test, verdict_exit=verify, export_exit=exported, inventory_issues=issues,
                      passed=verdict_ok(build,test,verify,exported,issues))
    except Exception as error:
        report['error'] = str(error)
    finally:
        if boot is not None and boot.poll() is None:
            boot.terminate()
            try: boot.wait(timeout=5)
            except subprocess.TimeoutExpired:
                boot.kill(); boot.wait()
        if boot_log is not None and not boot_log.closed:
            boot_log.close()
        if simulator and re.fullmatch(r'[0-9A-Fa-f-]{36}',simulator):
            call('shutdown',['xcrun','simctl','shutdown',simulator])
            call('delete',['xcrun','simctl','delete',simulator])
        report['end']=now(); save()
        summary = f"## Fast Mac advisory\n\nPassed: {report['passed']}. Existing CI is unchanged.\n\n"
        summary += '| Command | Exit | Seconds |\n| --- | ---: | ---: |\n'
        summary += ''.join(f"| {r['name']} | {r['exit_code']} | {r['seconds']} |\n" for r in report['commands'])
        if report.get('error'): summary += '\nError: '+report['error']+'\n'
        (out/'summary.md').write_text(summary)
        if os.environ.get('GITHUB_STEP_SUMMARY'):
            with open(os.environ['GITHUB_STEP_SUMMARY'],'a') as stream: stream.write(summary)
    return 0 if report['passed'] else 1


if __name__=='__main__':
    raise SystemExit(main())
