from pathlib import Path
import json
import sys
import unittest
import tempfile
import shutil
import subprocess
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import plan
import run


class ScopeControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.timing=json.loads((plan.ROOT/'scripts/ci/ui_timings.json').read_text())
        cls.suites,cls.files=plan.inventory(plan.ROOT)

    def select(self, paths, diff=''):
        return plan.select(plan.ROOT,paths,diff,self.timing)

    def test_fixed_smoke_retains_security_regression_and_no_broad_escalation(self):
        m=self.select(['scripts/ci/fast/run.py'],'diff --git a/scripts/ci/fast/run.py b/scripts/ci/fast/run.py\n+privacy Grant Recovery Unicode')
        self.assertEqual(len(m['selection']),11)
        self.assertEqual(m['areas'],[])
        self.assertIn('-only-testing:ClubhouseGoUITests/CompanionPermissionMenuUITests/testFullAccessConfirmationExplainsUnpromptedEditsAndCommands',m['selection'])
        self.assertEqual(m['estimate']['unknown_methods_at_60s'],0)
        self.assertGreater(len(m['deferred']),50)

    def test_every_protected_area_keeps_whole_proofs_over_budget(self):
        scope=plan.module(plan.ROOT/'scripts/ci/ui_scope.py','scope_for_test')
        for area in plan.PROTECTED:
            with self.subTest(area=area):
                keyword=scope.JOURNEYS[area][0][0]
                m=self.select(['Annex/Annex/Companion/Domain/'+keyword+'.swift'])
                for proof in scope.JOURNEYS[area][1]:
                    self.assertIn('-only-testing:ClubhouseGoUITests/'+proof.split('/')[0],m['selection'])
                self.assertTrue(m['estimate']['over_target'])

    def test_edited_hosted_and_ui_classes_are_whole_and_subsume_smoke(self):
        m=self.select(['Annex/AnnexUITests/CompanionPreviewSmokeTests.swift',
                       'Annex/AnnexTests/CompanionDispatcherNameTests.swift'])
        selected={r['selector']:r for r in m['selected']}
        for key in ['ClubhouseGoUITests/CompanionPreviewSmokeTests','ClubhouseGoTests/CompanionDispatcherNameTests']:
            self.assertEqual(selected[key]['methods'],self.suites[key]['methods'])
        self.assertFalse(any(s.startswith('-only-testing:ClubhouseGoUITests/CompanionPreviewSmokeTests/') for s in m['selection']))

    def test_hub_protected_hunk_and_unknown_are_not_silently_lost(self):
        path='Annex/Annex/Companion/Domain/CompanionStore.swift'
        m=self.select([path],f'diff --git a/{path} b/{path}\n@@ -1 +1 @@ func updateGrantPermissions\n+change')
        self.assertIn('security',m['areas'])
        self.assertIn(path,m['unmapped_product_files'])
        self.assertIn('-only-testing:ClubhouseGoUITests/CompanionGrantRequestUITests',m['selection'])

    def test_hub_enclosing_names_distinguish_unrelated_methods(self):
        clean=plan.module(plan.ROOT/'scripts/ci/verify_selection.py','hub_clean').code_only
        text='extension CompanionStore {\n func updateGrant() {\n  let x = 1\n }\n func renderProjects() {\n  let y = 2\n }\n}\n'
        self.assertEqual(plan.enclosing_names(text,[(3,1)],clean),['CompanionStore','updateGrant'])
        self.assertEqual(plan.enclosing_names(text,[(6,1)],clean),['CompanionStore','renderProjects'])
        self.assertEqual(plan.enclosing_names(text,[(12,1)],clean),[])
        quoted='--- "a/x.swift"\n+++ "b/x.swift"\n@@ -3,1 +3,0 @@\n-x'
        parser=plan.module(plan.ROOT/'scripts/ci/ui_scope.py','hub_paths').diff_path
        self.assertEqual(plan.hunk_ranges(quoted,parser)['x.swift'],{'before':[(3,1)],'after':[(3,0)]})

    def test_old_hub_owner_survives_deleted_line_without_visible_keyword(self):
        # A generic changed expression inside a security owner must not depend
        # on Git's optional @@ display context containing the owner name.
        path='Annex/Annex/Companion/Domain/CompanionStore.swift'
        text='extension CompanionStore {\n func updateGrant() {\n  let generic = 1\n }\n}\n'
        scope=plan.module(plan.ROOT/'scripts/ci/ui_scope.py','hub_scope')
        diff=f'--- a/{path}\n+++ b/{path}\n@@ -3,1 +3,0 @@\n-  let generic = 1'
        mapping=plan.hub_mapping(plan.ROOT,[path],diff,scope,{path:text})
        self.assertIn('updateGrant',mapping[0]['enclosing_names'])
        self.assertIn('security',mapping[0]['areas'])
        with patch.object(plan,'hub_mapping',return_value=mapping):
            m=self.select([path],diff)
        self.assertIn('-only-testing:ClubhouseGoUITests/CompanionGrantRequestUITests',m['selection'])
        self.assertNotIn(path,m['unmapped_product_files'])

    def test_default_closures_do_not_hide_the_function_owner(self):
        clean=plan.module(plan.ROOT/'scripts/ci/verify_selection.py','closure_clean').code_only
        source=('extension CompanionStore {\n'
                ' class func updateGrant(done: () -> Void = { let x = "}" }) {\n'
                '  let generic = 1\n }\n'
                ' func unrelated() {\n  let other = 2\n }\n}\n')
        self.assertEqual(plan.enclosing_names(source,[(3,1)],clean),['CompanionStore','updateGrant'])
        self.assertEqual(plan.enclosing_names(source,[(6,1)],clean),['CompanionStore','unrelated'])

    def test_every_hub_protected_owner_routes_whole_classes_after_or_before_edit(self):
        scope=plan.module(plan.ROOT/'scripts/ci/ui_scope.py','hub_protected_scope')
        path='Annex/Annex/Companion/Domain/CompanionStore.swift'
        for area,owner in [('privacy','captureScreenshot'),('security','updateGrant'),
                           ('destructive','forgetEverything'),('data','restoreDraft')]:
            for side in ['after','before']:
                with self.subTest(area=area,side=side),tempfile.TemporaryDirectory() as directory:
                    root=Path(directory)
                    (root/'scripts/ci').mkdir(parents=True)
                    for name in ['ui_scope.py','verify_selection.py']:
                        shutil.copyfile(plan.ROOT/'scripts/ci'/name,root/'scripts/ci'/name)
                    source=f'extension CompanionStore {{\n func {owner}() {{\n  let generic = 1\n }}\n}}\n'
                    target=root/path;target.parent.mkdir(parents=True)
                    target.write_text(source if side=='after' else '')
                    counts='-3,0 +3,1' if side=='after' else '-3,1 +3,0'
                    diff=f'--- a/{path}\n+++ b/{path}\n@@ {counts} @@\n'
                    with patch.object(plan,'inventory',return_value=(self.suites,self.files)):
                        m=plan.select(root,[path],diff,self.timing,{path:source} if side=='before' else {})
                    self.assertIn(area,m['areas'])
                    self.assertIn(owner,m['hub_mapping'][0]['enclosing_names'])
                    self.assertNotIn(path,m['unmapped_product_files'])
                    selected={r['selector']:r for r in m['selected']}
                    for proof in scope.JOURNEYS[area][1]:
                        key='ClubhouseGoUITests/'+proof.split('/')[0]
                        self.assertEqual(selected[key]['methods'],self.suites[key]['methods'])
                    keywords=list(scope.JOURNEYS[area][0])+list(plan.EXTRA_RISK.get(area,()))
                    for key in self.suites:
                        if key.startswith('ClubhouseGoTests/') and any(k.lower() in key.lower() for k in keywords):
                            self.assertEqual(selected[key]['methods'],self.suites[key]['methods'])
                    self.assertTrue(m['estimate']['over_target'])

    def test_a_mapped_hunk_does_not_hide_a_second_unplaced_hunk(self):
        path='Annex/Annex/Companion/Domain/CompanionStore.swift'
        source='extension CompanionStore {\n func updateGrant() {\n  let a = 1\n }\n func genericWork() {\n  let b = 2\n }\n}\n'
        scope=plan.module(plan.ROOT/'scripts/ci/ui_scope.py','mixed_hub_scope')
        diff=f'--- a/{path}\n+++ b/{path}\n@@ -3,1 +3,0 @@\n-a\n@@ -6,1 +6,0 @@\n-b'
        mapping=plan.hub_mapping(plan.ROOT,[path],diff,scope,{path:source})[0]
        self.assertIn('security',mapping['areas'])
        self.assertTrue(mapping['unplaced'])
        self.assertTrue(any(row['side']=='before' and row['lines']==[6,1] and row['unplaced'] for row in mapping['owners']))

    def test_old_source_read_failure_is_not_silently_deferred(self):
        path='Annex/Annex/Companion/Domain/CompanionStore.swift'
        def git(command,**kwargs):
            if command[1:3]==['diff','--name-status']:
                return ('M\0'+path+'\0').encode()
            if command[1:3]==['diff','-U0']:
                return f'--- a/{path}\n+++ b/{path}\n@@ -3,1 +3,0 @@'
            if command[1]=='ls-tree':
                return path+'\n'
            if command[1]=='show':
                raise subprocess.CalledProcessError(128,command)
            self.fail('Unexpected Git command: '+repr(command))
        with patch.object(plan.subprocess,'check_output',side_effect=git),patch.object(sys,'argv',['plan.py']):
            with self.assertRaises(subprocess.CalledProcessError):
                plan.main()

    def test_ordinary_hosted_never_exceeds_discretionary_budget(self):
        m=self.select(['Annex/Annex/Companion/Domain/CompanionProjectPage.swift'])
        self.assertLessEqual(m['estimate']['ordinary_hosted_seconds'],180)
        self.assertTrue(m['existing_ci_unchanged'])
        self.assertTrue(m['advisory'])
        self.assertTrue(any(r['suite']=='ClubhouseGoUITests/CompanionHeaderReflowUITests' for r in m['deferred']))

    def test_shared_ui_rows_keep_advisory_p75_and_hosted_measurements(self):
        suites = {'ClubhouseGoUITests/Example': {'methods': ['testOne']},
                  'ClubhouseGoTests/Owner': {'methods': ['testDrain']}}
        shared = {'methods': {'Example': {'testOne': [40, 1, 10, 30, 35, 10]}},
                  'hosted': {'Owner/testDrain': {'n': 2, 'p75': 0.3}}}
        self.assertEqual(plan.cost('ClubhouseGoUITests/Example/testOne', suites, shared), (30, 0))
        self.assertEqual(plan.cost('ClubhouseGoTests/Owner/testDrain', suites, shared), (0.3, 0))

    def test_unknown_timing_reserves_sixty_and_missing_smoke_fails(self):
        empty={'methods':{},'hosted':{}}
        m=plan.select(plan.ROOT,[], '',empty)
        self.assertEqual(m['estimate']['test_p75_seconds'],660)
        self.assertEqual(m['estimate']['unknown_methods_at_60s'],11)
        with self.assertRaises(KeyError):
            plan.cost('ClubhouseGoTests/NoSuchClass',self.suites,empty)


class VerdictControls(unittest.TestCase):
    def test_tool_errors_missing_inventory_and_red_are_not_success(self):
        self.assertTrue(run.verdict_ok(0,0,0,0,[]))
        self.assertTrue(run.verdict_ok(0,65,0,0,[]))
        for args in [(0,17,0,0,[]),(0,0,1,0,[]),(0,0,0,9,[]),(0,0,0,0,['missing']),(1,0,0,0,[])]:
            self.assertFalse(run.verdict_ok(*args))

    def test_real_swift_suite_identity_must_have_every_terminal(self):
        suite='CompanionDispatcherNameTests'
        methods=plan.inventory(plan.ROOT)[0]['ClubhouseGoTests/'+suite]['methods']
        manifest={'selection':['-only-testing:ClubhouseGoTests/'+suite],
                  'selected':[{'selector':'ClubhouseGoTests/'+suite,'methods':methods}]}
        def result(names):
            return {'testNodes':[{'nodeType':'Unit test bundle','name':'ClubhouseGoTests','children':[
                {'nodeType':'Test Suite','name':suite,'children':[
                    {'nodeType':'Test Case','nodeIdentifier':suite+'/'+m+'()','name':m+'()', 'result':'Passed'} for m in names]}]}]}
        self.assertEqual(run.inventory_issues(manifest,result(methods)),[])
        self.assertTrue(any(methods[0] in s for s in run.inventory_issues(manifest,result(methods[1:]))))
        self.assertTrue(run.inventory_issues(manifest,{}))

    def test_workflow_is_advisory_ready_pr_only_and_owned_files(self):
        text=(plan.ROOT/'.github/workflows/ci-fast.yml').read_text()
        self.assertIn('types: [opened, reopened, synchronize, ready_for_review, labeled]',text)
        self.assertIn('github.event.pull_request.draft == false',text)
        self.assertIn("contains(github.event.pull_request.labels.*.name, 'ci:fast-mac')",text)
        self.assertIn("github.event.label.name == 'ci:fast-mac'",text)
        self.assertNotIn('auto_merge',text)
        self.assertNotIn('pull_request_target',text)
        self.assertEqual(text.count('runs-on: macos-26'),1)
        self.assertNotIn('workflow_dispatch',text)
        self.assertNotIn('continue-on-error',text)


if __name__=='__main__':unittest.main()
