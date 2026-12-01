import importlib.util
import os
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('linux_probe', Path(__file__).parents[1] / 'probe.py')
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class CheckoutIdentityTests(unittest.TestCase):
    def test_hosted_identity_does_not_need_git_ownership(self):
        with patch.dict(os.environ, {'GITHUB_SHA': 'exact-checkout'}), patch.object(probe.subprocess, 'check_output') as call:
            self.assertEqual(probe.checkout_sha(), 'exact-checkout')
            call.assert_not_called()

    def test_local_fallback_trust_is_command_scoped_and_exact(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(probe.subprocess, 'check_output', return_value='local-sha\n') as call:
            self.assertEqual(probe.checkout_sha(), 'local-sha')
            self.assertEqual(call.call_args.args[0], ['git', '-c', f'safe.directory={Path.cwd()}', 'rev-parse', 'HEAD'])
