"""Execute the workflow's update and staging commands in an isolated repository."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / '.github/workflows/update-bundle-ids.yml').read_text()


@unittest.skipUnless(all(shutil.which(x) for x in ('node', 'jq', 'bash')), 'requires node, jq and bash')
class BundleWorkflowTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.apps = self.root / 'Apps'
        self.apps.mkdir()
        self.data = self.root / '.github/data'
        self.data.mkdir(parents=True)
        self.scripts = self.root / '.github/scripts'
        self.scripts.mkdir()
        shutil.copy(ROOT / '.github/scripts/update-bundle-ids.js', self.scripts)
        (self.data / 'bundle-id-overrides.json').write_text(json.dumps({
            'overrides': {'first': 'org.example.correct', 'package': 'org.example.guess'}}))
        (self.apps / 'first.json').write_text('{"name":"First"}')
        (self.apps / 'package.json').write_text('{"name":"Package","type":"app","bundleId":"org.example.real"}')
        self.output = self.root / 'output'
        self.env = dict(PATH=os.environ['PATH'], FORCE_RECHECK='true', RUNNER_TEMP=str(self.root),
                        GITHUB_OUTPUT=str(self.output), GITHUB_STEP_SUMMARY=str(self.root / 'summary'))
        self.update = textwrap.dedent(WORKFLOW.split('id: update', 1)[1].split('run: |', 1)[1]
                                      .split('      - name: Commit changes', 1)[0])
        subprocess.run(['git', 'init', '-q'], cwd=self.root, check=True)

    def run_update(self):
        return subprocess.run(['bash', '-ec', self.update], cwd=self.root, env=self.env,
                              capture_output=True, text=True)

    def test_forced_scan_preserves_teams_application_id(self):
        (self.apps / 'first.json').unlink()
        overrides = ROOT / '.github/data/bundle-id-overrides.json'
        self.assertEqual(json.loads(overrides.read_text())['overrides']['microsoft_teams'], 'com.microsoft.teams2')
        shutil.copy(overrides, self.data)
        teams = self.apps / 'microsoft_teams.json'
        shutil.copy(ROOT / 'Apps' / teams.name, teams)
        original = teams.read_bytes()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(teams.read_bytes(), original)
        cached = json.loads((self.data / 'bundle-id-cache.json').read_text())['apps']['microsoft_teams']
        self.assertEqual(cached['bundle_id'], 'com.microsoft.teams2')
        self.assertEqual(cached['source'], 'override')

    def test_partial_edit_cannot_reach_staging(self):
        (self.apps / 'zzz.json').write_text('{')
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads((self.apps / 'first.json').read_text())['bundleId'], 'org.example.correct')
        self.assertFalse(self.output.exists())
        self.assertIn("if: success() && steps.update.outputs.complete == 'true'", WORKFLOW)

    def test_no_completed_result_blocks_publication(self):
        (self.scripts / 'update-bundle-ids.js').write_text('process.exit(0)')
        (self.root / 'bundle-result.json').write_text('{}')
        self.assertNotEqual(self.run_update().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_only_completed_outputs_are_staged(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output.read_text().strip(), 'complete=true')
        self.assertEqual(json.loads((self.apps / 'package.json').read_text())['bundleId'], 'org.example.real')
        (self.root / 'node_modules').mkdir()
        (self.root / 'node_modules/unrelated').touch()
        staging = WORKFLOW.split('      - name: Commit changes', 1)[1].split('run: |', 1)[1].split('if git diff', 1)[0]
        subprocess.run(['bash', '-ec', textwrap.dedent(staging)], cwd=self.root, env=self.env, check=True)
        staged = subprocess.check_output(['git', 'diff', '--cached', '--name-only'], cwd=self.root, text=True)
        self.assertCountEqual(staged.splitlines(), ['Apps/first.json', '.github/data/bundle-id-cache.json',
                                                    '.github/data/unknown-apps.json'])
