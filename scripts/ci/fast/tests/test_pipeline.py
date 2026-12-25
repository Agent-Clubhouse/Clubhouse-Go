"""Real fast runner/verifier/inventory; only SDK/deinit build artifacts are stand-ins."""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import run

FAKE = r'''#!PYTHON
import json,os,sys
from pathlib import Path
args=sys.argv[1:]; name=Path(sys.argv[0]).name; mode=os.environ['CASE']
with open('calls.jsonl','a') as f:f.write(json.dumps([name]+args)+'\n')
if name=='python3':
 if args[:3]==['-m','unittest','discover'] or args[0]=='scripts/check-isolated-deinits.py':sys.exit(0)
 os.execv(sys.executable,[sys.executable]+args)
if name=='xcodebuild':
 if args[0]=='build-for-testing':
  p=Path('FastDerivedData/Build/Products');p.mkdir(parents=True,exist_ok=True);(p/'Fresh.xctestrun').write_text('fresh')
  sys.exit(1 if mode=='buildred' else 0)
 print('original native assertion' if mode=='red' else 'native complete')
 sys.exit(65 if mode=='exit65' else 17 if mode=='exit17' else 1 if mode=='red' else 0)
if args[:3]==['simctl','list','runtimes']:
 print(json.dumps({'runtimes':[{'isAvailable':True,'name':'iOS 26.0','version':'26.0','identifier':'runtime'}]}))
elif args[:3]==['simctl','list','devicetypes']:print(json.dumps({'devicetypes':[{'name':'iPhone 17 Pro','identifier':'type'}]}))
elif args[:2]==['simctl','create']:print('AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE')
elif args[:2]==['simctl','bootstatus']:sys.exit(7 if mode=='bootred' else 0)
elif args[:4]==['xcresulttool','get','test-results','summary']:
 print(json.dumps({'result':'Failed' if mode=='red' else 'Passed','passedTests':0 if mode=='empty' else 1,'failedTests':1 if mode=='red' else 0}))
elif args[:4]==['xcresulttool','get','test-results','tests']:
 if mode=='exportred':sys.exit(9)
 print(json.dumps({'testNodes':[{'nodeType':'UI test bundle','name':'ClubhouseGoUITests','children':[
 {'nodeType':'Test Suite','name':'RealUITests','children':[] if mode=='missing' else [
 {'nodeType':'Test Case','name':'testReal()','nodeIdentifier':'RealUITests/testReal()','result':'Failed' if mode=='red' else 'Passed'}]}]}]}))
'''


class PipelineControls(unittest.TestCase):
    def test_real_workflow_tail_and_readiness(self):
        for case in ['pass','exit65','red','missing','empty','exportred','exit17','buildred','bootred']:
            with self.subTest(case=case),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp); bin=root/'bin';bin.mkdir()
                for name in ['xcodebuild','xcrun','python3']:
                    f=bin/name;f.write_text(FAKE.replace('PYTHON',sys.executable,1));f.chmod(0o755)
                (root/'scripts/ci').mkdir(parents=True)
                shutil.copyfile(run.ROOT/'scripts/ci/verify_selection.py',root/'scripts/ci/verify_selection.py')
                shutil.copyfile(run.ROOT/'scripts/verify-xcresult.py',root/'scripts/verify-xcresult.py')
                # The verifiers import the quarantine registry (#690) and the shared xcresult reader; copy them too.
                for name in ('quarantine.py', 'quarantine.json', 'xcresult.py'):
                    shutil.copyfile(run.ROOT/'scripts/ci'/name, root/'scripts/ci'/name)
                (root/'Annex/AnnexUITests').mkdir(parents=True)
                (root/'Annex/AnnexUITests/Real.swift').write_text('class RealUITests: XCTestCase { func testReal() {} }')
                (root/'fast-results').mkdir()
                manifest={'checkout_sha':'exact','selection':['-only-testing:ClubhouseGoUITests/RealUITests'],
                          'selected':[{'selector':'ClubhouseGoUITests/RealUITests','methods':['testReal']}]}
                (root/'fast-results/manifest.json').write_text(json.dumps(manifest))
                # Existing verifier/deinit commands inherit the same working directory.
                previous=Path.cwd()
                # Each case has its own root: never reuse a registry module cached from another (deleted) root.
                sys.modules.pop('quarantine',None)
                try:
                    os.chdir(root)
                    with patch.object(run,'ROOT',root),patch.object(sys,'argv',['run.py']),patch.dict(os.environ,{'PATH':str(bin)+os.pathsep+os.environ['PATH'],'CASE':case}),contextlib.redirect_stdout(io.StringIO()):
                        rc=run.main()
                finally:
                    os.chdir(previous)
                    sys.modules.pop('quarantine',None)
                report=json.loads((root/'fast-results/execution.json').read_text())
                self.assertEqual(rc==0,case in ['pass','exit65'],report)
                self.assertEqual(report['passed'],case in ['pass','exit65'])
                calls=[json.loads(x) for x in (root/'calls.jsonl').read_text().splitlines()]
                self.assertIn(['xcrun','simctl','delete','AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'],calls)
                test_calls=[c for c in calls if c[:2]==['xcodebuild','test-without-building']]
                self.assertEqual(bool(test_calls),case not in ['buildred','bootred'])
                if case=='red':
                    self.assertTrue((root/'fast-results/inventory.json').exists(),report)
                    self.assertIn('original native assertion',(root/'fast-results/tests.log').read_text())
                if case=='missing':self.assertTrue(report.get('inventory_issues'),report)


if __name__=='__main__':unittest.main()
