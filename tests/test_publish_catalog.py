import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / '.github/scripts'))
spec = importlib.util.spec_from_file_location('publish_catalog', Path(__file__).resolve().parents[1] / '.github/scripts/publish_catalog.py')
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)

class PublicationTests(unittest.TestCase):
    def test_formula_alias_uses_the_complete_published_app_package(self):
        data = dict(name='Azure CLI', version='2.90.0', bundleId='com.example.azurecli', homebrew_formula='azure-cli',
                    packaging_recipe='azure-cli-universal-v1', type='app',
                    fileName='azure_cli_2.90.0.pkg',
                    url='https://intunebrew.blob.core.windows.net/pkg/azure_cli_2.90.0.pkg', sha='a'*64)
        Path('Apps/azure_cli.json').write_text(json.dumps(data))
        publisher.publish()
        self.assertEqual(publisher.source_token(data), 'azure-cli')
        self.assertNotIn('homebrew_cask', data)
        self.assertEqual(json.loads(Path('Formulas/azure-cli.json').read_text()), json.loads(Path('Apps/azure_cli.json').read_text()))

    def test_formula_recipe_without_packaged_type_cannot_replace_legacy_alias(self):
        Path('Formulas').mkdir()
        Path('Formulas/azure-cli.json').write_text('{"previous":true}')
        Path('Apps/azure_cli.json').write_text(json.dumps(dict(name='Azure CLI', version='2.90.0', bundleId='com.example.azurecli', homebrew_formula='azure-cli', packaging_recipe='azure-cli-universal-v1')))
        publisher.publish()
        self.assertEqual(json.loads(Path('Formulas/azure-cli.json').read_text()), {'previous':True})

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.previous = os.getcwd()
        os.chdir(self.temp.name)
        subprocess.run(['git', 'init', '-q'], check=True)
        Path('Apps').mkdir()
        for name in ['healthy', 'broken', 'other']:
            self.write(name, '1')
        subprocess.run(['git', 'add', '.'], check=True)
        subprocess.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'baseline'], check=True)
    def tearDown(self):
        os.chdir(self.previous)
        self.temp.cleanup()
    def write(self, name, version, **extra):
        data = dict(name=name, version=version, homebrew_cask=name, bundleId='com.example.' + name)
        data.update(extra)
        Path(f'Apps/{name}.json').write_text(json.dumps(data))
    def test_invalid_bundle_id_update_retains_valid_previous_entry(self):
        for value in [None, '', '   ', 42, False]:
            with self.subTest(value=value):
                self.write('broken', '2', bundleId=value)
                state, _ = publisher.publish()
                self.assertEqual(json.loads(Path('Apps/broken.json').read_text())['version'], '1')
                self.assertEqual(state['failedApps'], [{'app':'broken', 'stage':'bundle ID validation'}])
                self.assertIn('broken', json.loads(Path('supported_apps.json').read_text()))
    def test_publish_preserves_pale_moon_bundle_id_with_space(self):
        identifier = 'org.mozilla.pale moon'
        self.write('pale_moon', '35.2.0', homebrew_cask='pale-moon', bundleId=identifier)
        state, _ = publisher.publish()
        self.assertEqual(state['failedApps'], [])
        self.assertEqual(json.loads(Path('Apps/pale_moon.json').read_text())['bundleId'], identifier)
        self.assertTrue(json.loads(Path('supported_apps.json').read_text())['pale_moon']
                        .endswith('/Apps/pale_moon.json'))
    def test_new_app_missing_bundle_id_is_omitted(self):
        Path('Apps/new.json').write_text(json.dumps(dict(name='New', version='1')))
        state, _ = publisher.publish()
        self.assertFalse(Path('Apps/new.json').exists())
        self.assertNotIn('new', json.loads(Path('supported_apps.json').read_text()))
        self.assertIn({'app':'new', 'stage':'bundle ID validation'}, state['failedApps'])
    def test_invalid_previous_bundle_id_is_not_published(self):
        self.write('broken', '1', bundleId=None)
        subprocess.run(['git', 'add', 'Apps/broken.json'], check=True)
        subprocess.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'invalid old entry'], check=True)
        state, _ = publisher.publish()
        self.assertTrue(Path('Apps/broken.json').exists())
        self.assertNotIn('broken', json.loads(Path('supported_apps.json').read_text()))
        self.assertEqual(state['appCount'], 2)
    def test_deprecated_entry_without_bundle_id_stays_excluded(self):
        self.write('broken', '1', deprecated=True, bundleId=None)
        state, _ = publisher.publish()
        self.assertNotIn('broken', json.loads(Path('supported_apps.json').read_text()))
        self.assertEqual(state['status'], 'healthy')
    def test_failed_collection_retains_previous_version_and_healthy_update(self):
        self.write('healthy', '2')
        self.write('broken', '2')
        Path('collection-report.json').write_text(json.dumps({'failures':[{'cask':'broken','stage':'collection'}], 'collisions':[]}))
        state, feed = publisher.publish()
        self.assertEqual(json.loads(Path('Apps/broken.json').read_text())['version'], '1')
        self.assertEqual(state['status'], 'degraded')
        self.assertEqual([u['appName'] for u in feed['updates']], ['healthy'])
    def test_failed_packaging_restores_entry(self):
        self.write('broken', '2')
        Path('packaging-failed-apps.txt').write_text('broken\n')
        publisher.publish()
        self.assertEqual(json.loads(Path('Apps/broken.json').read_text())['version'], '1')
    def test_version_evidence_and_exact_text_refresh_do_not_offer_an_update(self):
        self.write('healthy', '1', sha='c' * 64, url='https://example.invalid/refreshed.dmg')
        Path('collection-report.json').write_text(json.dumps({
            'failures': [], 'collisions': [],
            'versionEvidence': [{'cask': 'healthy', 'action': 'REFRESH',
                                 'relation': 'EXACT', 'observedShort': '1',
                                 'artifactSha256': 'c' * 64, 'verified': True}]}))
        state, feed = publisher.publish()
        self.assertEqual(state['status'], 'healthy')
        self.assertEqual(feed['updates'], [])
        self.assertEqual(json.loads(Path('Apps/healthy.json').read_text())['sha'], 'c' * 64)
    def test_invalid_new_package_is_omitted(self):
        Path('README.md').write_text('Apps_Available-4-blue\n')
        self.write('new', '2', type='app', url='https://vendor.test/app.zip')
        state, _ = publisher.publish()
        self.assertFalse(Path('Apps/new.json').exists())
        self.assertEqual(state['appCount'], 3)
        self.assertIn('Apps_Available-3-blue', Path('README.md').read_text())
    def test_scoped_run_does_not_refresh_full_scan(self):
        Path('catalog-sync.json').write_text(json.dumps({'lastFullSyncAt':'2026-01-01T00:00:00Z','status':'degraded','failedApps':[]}))
        state, _ = publisher.publish('partial')
        self.assertEqual(state['lastFullSyncAt'], '2026-01-01T00:00:00Z')
        self.assertEqual(state['status'], 'degraded')
    def test_package_version_must_match(self):
        data = dict(type='app', version='1.2', fileName='test_1.20.pkg', url='https://intunebrew.blob.core.windows.net/pkg/test_1.20.pkg', sha='a'*64)
        self.assertFalse(publisher.valid_package(data))

    def test_identity_correction_evidence_is_published_without_inventing_a_version_update(self):
        evidence = dict(inspector='dmg-identity/1', artifactSha256='a'*64, url='https://example.test/a.dmg', appName='Fixture.app', bundleId='org.example.corrected')
        self.write('healthy', '1', bundleId=evidence['bundleId'], bundleIdEvidence=evidence, sha='a'*64, url=evidence['url'])
        Path('collection-report.json').write_text(json.dumps({'failures': [], 'collisions': [], 'identityBackfill': {'lastAttempted': 'healthy'}}))
        state, feed = publisher.publish()
        app = json.loads(Path('Apps/healthy.json').read_text())
        self.assertEqual(app['bundleIdEvidence'], evidence)
        self.assertEqual(app['version'], '1')
        self.assertEqual(state['identityBackfill'], {'lastAttempted': 'healthy'})
        self.assertEqual(feed['updates'], [])
        self.assertIn('healthy', json.loads(Path('supported_apps.json').read_text()))

    def test_scoped_or_empty_backfill_keeps_full_run_cursor(self):
        for scope, progress in [('partial', {'lastAttempted': 'new'}), ('all', None), ('all', {'lastAttempted': '../invalid'})]:
            with self.subTest(scope=scope, progress=progress):
                Path('catalog-sync.json').write_text(json.dumps({'identityBackfill': {'lastAttempted': 'old'}}))
                Path('collection-report.json').write_text(json.dumps({'failures': [], 'collisions': [], 'identityBackfill': progress}))
                state, _ = publisher.publish(scope)
                self.assertEqual(state['identityBackfill'], {'lastAttempted': 'old'})

    def test_real_withdrawals_match_collector_and_published_catalog(self):
        from collect_app_info import WITHDRAWN_CASKS

        # Publish only the real catalog, without the synthetic setUp records.
        for fixture in Path('Apps').glob('*.json'):
            fixture.unlink()

        root = Path(__file__).resolve().parents[1]
        supported = json.loads((root / 'supported_apps.json').read_text())
        expected = []
        tokens = []
        for path in (root / 'Apps').glob('*.json'):
            raw = path.read_bytes()
            (Path('Apps') / path.name).write_bytes(raw)
            data = json.loads(raw)
            token = data.get('homebrew_cask') or data.get('custom_source')
            if token in WITHDRAWN_CASKS:
                tokens.append(token)
                expected.append({'app': path.stem, 'name': data['name']})
                self.assertNotIn(path.stem, supported)
        self.assertCountEqual(tokens, WITHDRAWN_CASKS.keys())
        with patch.object(publisher, 'original', side_effect=Path.read_bytes):
            state, _ = publisher.publish()
        self.assertEqual(state['withdrawnApps'], sorted(expected, key=lambda row: row['app']))
        published = json.loads(Path('supported_apps.json').read_text())
        self.assertTrue(all(row['app'] not in published for row in expected))
        self.assertEqual(published, supported)

    @patch.object(publisher, 'withdrawn_tokens', return_value={'example'})
    def test_withdrawals_rebuilt_in_each_scope(self, tokens):
        path = Path('Apps/example_app.json')
        data = dict(name='Example App', homebrew_cask='example', bundleId='com.example.app')
        self.write('removed', '1', deprecated=True)
        Path('Apps/formula.json').write_text(json.dumps(dict(name='Formula', homebrew_formula='example', deprecated=True)))
        for scope in ('all', 'partial'):
            with self.subTest(scope=scope):
                path.write_text(json.dumps(dict(data, deprecated=True)))
                publisher.publish(scope)
                state = json.loads(Path('catalog-sync.json').read_text())
                self.assertEqual(state['withdrawnApps'], [{'app': 'example_app', 'name': 'Example App'}])
                path.write_text(json.dumps(data))
                publisher.publish(scope)
                self.assertEqual(json.loads(Path('catalog-sync.json').read_text())['withdrawnApps'], [])
                self.assertIn('example_app', json.loads(Path('supported_apps.json').read_text()))

    def test_withdrawals_leave_other_sync_fields_unchanged(self):
        self.write('held', '1', deprecated=True)
        previous = dict(lastFullSyncAt='old', lastSuccessfulSyncAt='older', status='degraded',
                        failedApps=[{'app': 'prior', 'stage': 'collection'}],
                        identityBackfill={'lastAttempted': 'cursor'}, checksumVerification={'verified': {}})
        for scope in ('all', 'partial'):
            Path('catalog-sync.json').write_text(json.dumps(previous))
            with patch.object(publisher, 'withdrawn_tokens', return_value={'held'}), patch.dict(os.environ, GITHUB_RUN_ID='42'):
                state, _ = publisher.publish(scope)
            now = state['lastPublishedAt']
            expected = dict(previous, schemaVersion=1, appCount=3, lastPublishedAt=now,
                            runUrl='https://github.com/ugurkocde/IntuneBrew/actions/runs/42',
                            withdrawnApps=[{'app': 'held', 'name': 'held'}])
            if scope == 'all':
                expected.update(lastFullSyncAt=now, lastSuccessfulSyncAt=now, status='healthy', failedApps=[])
            self.assertEqual(state, expected)

    @patch.object(publisher, 'withdrawn_tokens', return_value={'bad', 'held'})
    def test_invalid_withdrawals_warn_and_keep_valid_entries(self, tokens):
        self.write('held', '1', deprecated=True)
        invalid = {'bad key\n::error::%0A': 'Private', 'space': ' Example', 'control': 'Ex\nample',
                   'leading_bom': '\ufeffExample', 'trailing_bom': 'Example\ufeff',
                   'empty': '', 'missing': None, 'long': 'a' * 201, 'emoji': '😀' * 101, 'surrogate': '\ud800'}
        for key, name in invalid.items():
            Path(f'Apps/{key}.json').write_text(json.dumps(dict(homebrew_cask='bad', deprecated=True, name=name)))
        with patch('sys.stdout', new_callable=io.StringIO) as output:
            publisher.publish()
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), len(invalid))
        for line in lines:
            self.assertRegex(line, r'^::warning::Skipping invalid or duplicate withdrawn app: [a-zA-Z0-9_.+-]+$')
        self.assertIn('bad_key___error___0A', output.getvalue())
        state = json.loads(Path('catalog-sync.json').read_text())
        self.assertEqual(state['withdrawnApps'], [{'app': 'held', 'name': 'held'}])

    def test_withdrawal_limits(self):
        candidates = {str(i): 'A' for i in reversed(range(501))}
        with patch('sys.stdout', new_callable=io.StringIO) as output:
            entries = publisher.withdrawn_apps(candidates)
        self.assertEqual([row['app'] for row in entries], sorted(candidates)[:500])
        self.assertRegex(output.getvalue(), r'^::warning::.*500')
        with patch('sys.stdout', new_callable=io.StringIO) as output:
            entries = publisher.withdrawn_apps({'App': 'One', 'aPP': 'Two', 'a' * 129: 'Long'})
        self.assertEqual(entries, [{'app': 'App', 'name': 'One'}])
        self.assertEqual(output.getvalue().count('::warning::'), 2)

    def test_unreadable_withdrawals_only_omit_optional_field(self):
        Path('catalog-sync.json').write_text(json.dumps({'withdrawnApps': [{'app': 'old', 'name': 'Old'}]}))
        for error in (OSError, SyntaxError, RuntimeError):
            with patch.object(publisher, 'withdrawn_tokens', side_effect=error), patch('sys.stdout', new_callable=io.StringIO) as output:
                publisher.publish('partial')
            self.assertRegex(output.getvalue(), r'^::warning::.*WITHDRAWN_CASKS')
            state = json.loads(Path('catalog-sync.json').read_text())
            self.assertNotIn('withdrawnApps', state)
            self.assertEqual(state['appCount'], 3)
            self.assertIn('healthy', json.loads(Path('supported_apps.json').read_text()))
