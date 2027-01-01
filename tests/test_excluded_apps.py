import json
import os
from dataclasses import replace
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.github/scripts'))
import collect_app_info as collector
import commit_catalog
import publish_catalog as publisher

REASON = 'Excluded from catalog at owner request.'
LISTS = ('app_urls', 'homebrew_cask_urls', 'pkg_urls', 'pkg_in_dmg_urls', 'pkg_in_pkg_urls')


class ExclusionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(temp.name)
        self.enterContext(patch.dict(os.environ, {}, clear=True))
        Path('Apps').mkdir()

    def test_reviewed_withdrawals_have_a_documented_reason(self):
        rows = (ROOT / 'EXCLUDED_APPS.md').read_text().splitlines()
        documented = {name for row in rows if row.startswith('| ') and row.split('|')[2].strip()
                      for name in row.split('|')[1].strip().split(', ')}
        for entry in json.loads((ROOT / 'catalog-sync.json').read_text())['withdrawnApps']:
            manifest = json.loads((ROOT / 'Apps' / (entry['app'] + '.json')).read_text())
            if manifest.get('homebrew_cask') in collector.WITHDRAWN_CASKS:
                self.assertIn(entry['name'], documented)

    def test_collection_filters_before_prefetch_and_scrapers(self):
        url = 'https://formulae.brew.sh/api/cask/superduper.json'
        sources = {key: [url] for key in LISTS}
        sources['app_urls'].append(url.replace('/cask/', '/formula/'))
        vendor = replace(collector.DIRECT_VENDOR_DMG_APPS[0], slug='superduper')
        alias = replace(vendor, slug='another_slug', name='SuperDuper!')
        with patch.multiple(collector, **sources, custom_scrapers=['superduper.sh', vendor, alias]), \
                patch.object(collector, 'prefetch_cask_data') as prefetch, \
                patch.object(collector, 'get_homebrew_app_info', side_effect=ValueError) as fetch, \
                patch.object(collector, 'collect_direct_vendor_dmg') as direct, \
                patch.object(collector.subprocess, 'run') as shell, \
                patch.object(collector, 'update_readme_apps'), \
                patch.object(collector, 'update_readme_with_latest_changes'):
            collector.main()
        prefetch.assert_called_once_with([])
        fetch.assert_not_called()
        direct.assert_not_called()
        shell.assert_not_called()
        self.assertEqual(list(Path('Apps').iterdir()), [])

    def test_readme_skips_excluded_app(self):
        Path('Logos').mkdir()
        readme = Path('README.md')
        readme.write_text('### 📱 Supported Applications\n## 🔧 Configuration\n')
        for name in ('SuperDuper!', 'superwhisper'):
            Path(f'Apps/{name}.json').write_text(json.dumps({'name': name, 'version': '1'}))
        with patch.object(collector, '__file__', str(Path.cwd() / '.github/scripts/collect_app_info.py')):
            collector.update_readme_apps([])
        self.assertIn('superwhisper', readme.read_text())
        self.assertNotIn('SuperDuper!', readme.read_text())

    def test_scoped_publication_filters_previous_failures(self):
        Path('Apps/keep.json').write_text('{"bundleId":"org.example.keep"}')
        other = {'app': 'cask:other', 'stage': 'collection'}
        sync = Path('catalog-sync.json')
        sync.write_text(json.dumps({'failedApps': [{'app': 'cask:superduper', 'stage': 'collection'}, other]}))
        with patch.object(publisher, 'original', return_value=None):
            publisher.publish(scope='scoped')
        self.assertEqual(json.loads(sync.read_text())['failedApps'], [other])

    def test_approved_request_stays_out_of_scoped_publication(self):
        import pending_requests as pending

        sources = {key: [] for key in LISTS}
        sources['homebrew_cask_urls'].append('https://formulae.brew.sh/api/cask/superduper.json')
        pending.save_state([{'issue': 42, 'casks': ['superduper'], 'recorded_at': '2020-01-01T00:00:00Z'}])
        with patch.multiple(collector, **sources, custom_scrapers=[]), \
                patch.object(collector, 'prefetch_cask_data') as prefetch, \
                patch.object(collector, 'get_homebrew_app_info', side_effect=ValueError) as fetch, \
                patch.object(collector, 'update_readme_apps'), \
                patch.object(collector, 'update_readme_with_latest_changes'):
            collector.main()
        prefetch.assert_called_once_with([])
        fetch.assert_not_called()

        # Even a stale artifact from an earlier build cannot fulfill this request.
        Path('Apps/keep.json').write_text('{"bundleId":"org.example.keep"}')
        stale = Path('Apps/superduper.json')
        stale.write_text('{"homebrew_cask":"superduper","version":"1","bundleId":"org.example.stale"}')
        with patch.object(publisher, 'original', return_value=None):
            publisher.publish(scope='scoped')
        self.assertFalse(stale.exists())
        self.assertNotIn('superduper', json.loads(Path('supported_apps.json').read_text()))
        pending.resolve()
        notices = json.loads(Path(pending.NOTIFICATIONS_FILE).read_text())
        self.assertEqual([(n['kind'], n['missing']) for n in notices], [('needs-review', ['superduper'])])
        self.assertEqual(pending.load_state()[0]['casks'], ['superduper'])

    def test_publication_removes_stale_files_and_quiet_feed(self):
        Path('Apps/keep.json').write_text('{"bundleId":"org.example.keep"}')
        Path('Apps/superduper.json').write_text('{}')
        for field in ('homebrew_cask', 'homebrew_formula', 'custom_source'):
            Path(f'Apps/{field}.json').write_text(json.dumps({field: 'superduper', 'bundleId': 'example'}))
        Path('collection-report.json').write_text(json.dumps({
            'failures': [{'cask': 'superduper', 'file': 'superduper.json', 'stage': 'collection'}],
            'collisions': []}))
        Path('latest-updates.json').write_text(json.dumps({'updates': [
            {'appName': 'superduper', 'previousVersion': '1', 'newVersion': '2'}]}))
        Path('README.md').write_text("| <img src='Logos/superduper.png'> SuperDuper! | 1 |\n| keep | 1 |\n")
        with patch.object(publisher, 'original', return_value=None):
            state, feed = publisher.publish()
        self.assertEqual(list(Path('Apps').iterdir()), [Path('Apps/keep.json')])
        self.assertEqual(list(json.loads(Path('supported_apps.json').read_text())), ['keep'])
        self.assertEqual(state['failedApps'], [])
        self.assertEqual(state['withdrawnApps'], [])
        self.assertEqual(feed['updates'], [])
        self.assertEqual(Path('README.md').read_text(), '| keep | 1 |\n')

    def test_restore_cannot_revive_excluded_source(self):
        path = Path('Apps/alias.json')
        with patch.object(publisher, 'original', return_value=b'{"custom_source":"superduper"}'):
            publisher.restore(path)
        self.assertFalse(path.exists())

    def test_stale_build_cannot_add_excluded_file(self):
        with self.assertRaises(ValueError):
            commit_catalog.merge_content('Apps/alias.json', None, b'{"homebrew_cask":"superduper"}', None)

    def run_build(self, base, target):
        revisions = {'HEAD': base, 'FETCH_HEAD': target}

        def git(command, *args, **kwargs):
            if command == 'rev-parse':
                return Mock(stdout=args[0].encode())
            if command == 'diff':
                return Mock(stdout=b'README.md', returncode=0)
            return Mock(stdout=b'')

        def content(ref, path):
            return revisions[ref] if path == '.github/scripts/request_sources.py' else None

        with patch.object(commit_catalog, 'git', side_effect=git) as calls, \
                patch.object(commit_catalog, 'content_at', side_effect=content) as read:
            commit_catalog.main()
        read.assert_any_call('FETCH_HEAD', '.github/scripts/request_sources.py')
        self.assertTrue(any(c.args[:2] == ('worktree', 'add') for c in calls.call_args_list))

    def test_new_exclusion_stops_running_build(self):
        with self.assertRaisesRegex(ValueError, 'exclusions changed'):
            self.run_build(b'CASK_NAMES = {}', b'EXCLUDED_CASKS = {"superduper": "SuperDuper!"}')

    def test_unrelated_recipe_change_allows_running_build(self):
        policy = b'EXCLUDED_CASKS = {"superduper": "SuperDuper!"}'
        self.run_build(policy, b'raise AssertionError("must not execute")\nCASK_NAMES = {}\n' + policy)

    def test_unreadable_exclusions_stop_running_build(self):
        for source in (b'EXCLUDED_CASKS = dict()', b'EXCLUDED_CASKS = {', b'EXCLUDED_CASKS = []',
                       b'EXCLUDED_CASKS = {"bad": 1}', b'EXCLUDED_CASKS = {}\nEXCLUDED_CASKS = {}'):
            with self.subTest(source=source), self.assertRaisesRegex(ValueError, 'Cannot read EXCLUDED_CASKS'):
                self.run_build(b'EXCLUDED_CASKS = {}', source)

    def test_repository(self):
        cache = json.loads((ROOT / '.github/data/bundle-id-cache.json').read_text())['apps']
        index = json.loads((ROOT / 'supported_apps.json').read_text())
        readme = (ROOT / 'README.md').read_text()
        tokens = {collector.get_cask_token(url) for key in LISTS for url in getattr(collector, key)}
        for token, expected in [('superduper', False), ('superwhisper', True)]:
            for collection in (index, readme.lower()):
                self.assertEqual(token in collection, expected)
            for path in (f'Apps/{token}.json', f'Logos/{token}.png'):
                self.assertEqual((ROOT / path).is_file(), expected)
        # An approved request may add the excluded source again; collection filters it.
        self.assertIn('superwhisper', tokens)
        self.assertEqual(cache['superwhisper']['bundle_id'], 'com.superduper.superwhisper')
        self.assertEqual(json.loads((ROOT / 'Apps/superwhisper.json').read_text())['bundleId'],
                         'com.superduper.superwhisper')

    def test_documented_exclusions(self):
        from request_sources import EXCLUDED_CASKS
        self.assertEqual(EXCLUDED_CASKS['superduper'], 'SuperDuper!')
        for name in EXCLUDED_CASKS.values():
            self.assertIn(f'| {name} | {REASON} |', (ROOT / 'EXCLUDED_APPS.md').read_text().splitlines())
