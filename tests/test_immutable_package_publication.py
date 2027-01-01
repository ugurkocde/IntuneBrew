import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.github/scripts'))

import commit_catalog
import publish_app_package
import reuse_cached_package


class ImmutablePackagePublicationTests(unittest.TestCase):
    def setUp(self):
        inspector = patch.object(publish_app_package, 'inspect_identity', return_value={
            'bundleId': 'app.new', 'appName': 'Example.app', 'installPath': '/Applications/Example.app'})
        inspector.start()
        self.addCleanup(inspector.stop)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.manifest = root / 'example.json'
        self.package = root / 'example_1.pkg'
        self.payload = b'xar!' + b'new package' * 8
        self.package.write_bytes(self.payload)
        self.sha = hashlib.sha256(self.payload).hexdigest()
        self.legacy_url = publish_app_package.PACKAGE_ROOT + self.package.name
        self.blob = f'packages/{self.sha}/{self.package.name}'
        self.url = publish_app_package.PACKAGE_ROOT + self.blob
        self.previous = {
            'version': '1',
            'type': 'app',
            'homebrew_cask': 'example',
            'url': self.legacy_url,
            'vendor_url': 'https://example.org/old.zip',
            'sha': 'a' * 64,
            'fileName': self.package.name,
        }
        self.current = {
            **self.previous,
            'url': 'https://example.org/new.zip',
            'vendor_url': 'https://example.org/new.zip',
        }
        self.manifest.write_text(json.dumps(self.current))

    def test_create_only_upload_precedes_manifest_change(self):
        store = {self.package.name: b'xar! old package'}

        def upload(argv, **kwargs):
            self.assertEqual(argv[:4], ['az', 'storage', 'blob', 'upload'])
            self.assertEqual(argv[argv.index('--overwrite') + 1], 'false')
            self.assertEqual(argv[argv.index('--name') + 1], self.blob)
            self.assertEqual(json.loads(self.manifest.read_text()), self.current)
            store[self.blob] = Path(argv[argv.index('--file') + 1]).read_bytes()
            return type('Result', (), {'returncode': 0})()

        with patch.object(publish_app_package.subprocess, 'run', side_effect=upload):
            url = publish_app_package.publish(self.package, self.manifest, 'app.new')

        updated = json.loads(self.manifest.read_text())
        self.assertEqual(url, self.url)
        self.assertEqual(updated['sha'], hashlib.sha256(store[self.blob]).hexdigest())
        self.assertEqual(updated['vendor_url'], self.current['vendor_url'])
        self.assertEqual(updated['fileName'], self.package.name)
        self.assertEqual(updated['bundleId'], 'app.new')
        self.assertEqual(store[self.package.name], b'xar! old package')

    def test_retry_reuses_collision_only_if_remote_bytes_match(self):
        with patch.object(publish_app_package.subprocess, 'run') as az:
            az.return_value.returncode = 1
            with patch.object(publish_app_package, 'urlopen', return_value=io.BytesIO(b'wrong')):
                with self.assertRaises(ValueError):
                    publish_app_package.publish(self.package, self.manifest, '')
            self.assertEqual(json.loads(self.manifest.read_text()), self.current)
            with patch.object(publish_app_package, 'urlopen', return_value=io.BytesIO(self.payload)):
                self.assertEqual(publish_app_package.publish(self.package, self.manifest, ''), self.url)

    def test_post_upload_manifest_failure_preserves_working_entry(self):
        with patch.object(publish_app_package.subprocess, 'run') as az:
            az.return_value.returncode = 0
            with patch.object(Path, 'replace', side_effect=OSError('fixture')):
                with self.assertRaises(OSError):
                    publish_app_package.publish(self.package, self.manifest, '')
        self.assertEqual(json.loads(self.manifest.read_text()), self.current)

    def test_only_committed_matching_source_and_recipe_are_reusable(self):
        select = reuse_cached_package.published_package_url
        self.assertIsNone(select(self.current, {}, 'example'))
        self.assertIsNone(select(self.current, self.previous, 'example'))
        self.assertEqual(select(self.previous, self.previous, 'example'), self.legacy_url)
        immutable = {**self.current, 'url': self.url, 'sha': self.sha}
        self.assertEqual(select(self.current, immutable, 'example'), self.url)
        self.assertIsNone(select(self.current, {**immutable, 'sha': 'a' * 64}, 'example'))
        self.assertIsNone(select({**self.current, 'version': '2'}, immutable, 'example'))
        recipe_current = {**self.current, 'homebrew_cask': 'logi-options+'}
        recipe_previous = {**immutable, 'homebrew_cask': 'logi-options+'}
        self.assertIsNone(select(recipe_current, recipe_previous, 'example'))

    def test_incident_entries_rebuild_then_reuse_the_replacement(self):
        entries = json.loads((Path(__file__).parent / 'fixtures/package_incident_entries.json').read_text())
        for key in ('bettermouse', 'glyphs'):
            with self.subTest(key=key):
                previous = entries[key]
                current = {**previous, 'url': previous['vendor_url']}
                self.assertIsNone(reuse_cached_package.published_package_url(current, previous, key))
                replacement_url = publish_app_package.PACKAGE_ROOT + f'packages/{self.sha}/{previous["fileName"]}'
                replacement = {**previous, 'url': replacement_url, 'sha': self.sha}
                self.assertEqual(reuse_cached_package.published_package_url(current, replacement, key), replacement_url)

    def test_concurrent_edit_cannot_separate_package_identity_from_evidence(self):
        base = dict(self.previous, bundleId='app.new')
        generated = dict(base, bundleIdEvidence=dict(inspector='pkgutil-v1', bundleId='app.new',
                                                     url=base['url'], appVersion='1', artifactSha256=base['sha']))
        for key in ('bundleId', 'sha', 'url', 'version'):
            current = {**base, key: 'other'}
            with self.assertRaisesRegex(ValueError, 'package identity'):
                commit_catalog.merge_content('Apps/example.json', json.dumps(base), json.dumps(generated),
                                             json.dumps(current))

    def test_catalog_merge_requires_the_inspected_receipt_version(self):
        base = dict(self.previous, bundleId='app.cli', packageIdentifier='app.cli', version='1')
        proof = dict(inspector='pkgutil-v1', bundleId='app.cli', packageIdentifier='app.cli',
                     url=base['url'], artifactSha256=base['sha'])
        for version in (None, '1'):
            if version:
                proof['packageVersion'] = version
            generated = dict(base, bundleIdEvidence=proof)
            current = dict(base, version='2') if version else dict(base, description='new description')
            with self.assertRaisesRegex(ValueError, 'package identity'):
                commit_catalog.merge_content('Apps/example.json', json.dumps(base), json.dumps(generated),
                                             json.dumps(current))
        merged = commit_catalog.merge_content('Apps/example.json', json.dumps(base), json.dumps(generated),
                                              json.dumps(dict(base, description='new description')))
        self.assertEqual(json.loads(merged)['bundleIdEvidence'], proof)

        # A wrapper receipt does not have to be the installed app's ID.
        del base['packageIdentifier']
        wrapper = dict(proof, packageIdentifier='app.wrapper')
        merged = commit_catalog.merge_content('Apps/example.json', json.dumps(base),
                                              json.dumps(dict(base, bundleIdEvidence=wrapper)),
                                              json.dumps(dict(base, description='new description')))
        self.assertEqual(json.loads(merged)['bundleIdEvidence'], wrapper)

    def test_catalog_merge_cannot_attach_a_concurrent_checksum_to_new_url(self):
        generated = {**self.previous, 'url': self.url}
        current = {**self.previous, 'sha': 'b' * 64}
        # Use the same hash on the two build entries so only the URL changes.
        base = {**self.previous, 'sha': self.sha}
        generated['sha'] = self.sha
        with self.assertRaisesRegex(ValueError, 'package URL or checksum'):
            commit_catalog.merge_content(
                'Apps/example.json', json.dumps(base), json.dumps(generated), json.dumps(current)
            )


    def formula_step(self, name):
        workflow = (ROOT / '.github/workflows/build-formula-packages.yml').read_text()
        script = workflow.split(f'      - name: {name}\n', 1)[1]
        script = script.split('        run: |\n', 1)[1].split('      - name:', 1)[0]
        return textwrap.dedent(script)

    def test_formula_reuse_preserves_checksum_and_looks_up_exact_architecture(self):
        script = self.formula_step('Process each formula')
        root = self.manifest.parent
        formulas = root / 'Formulas'
        formulas.mkdir()
        pkg = 'example_1_arm64.pkg'
        manifest = formulas / 'example.json'
        manifest.write_text(json.dumps({'url': publish_app_package.PACKAGE_ROOT + pkg, 'sha': self.sha}))
        artifacts = {
            'curl': """echo '{"versions":{"stable":"1"},"desc":"Fixture","homepage":"","dependencies":[]}'""",
            'uname': 'echo arm64',
            'az': f"""[ "$*" = "storage blob exists --container-name pkg --name {pkg} --query exists -o tsv" ] || exit 73
echo true""",
        }
        for name, body in artifacts.items():
            command = root / name
            command.write_text(f'#!/bin/bash\n{body}\n')
            command.chmod(0o755)
        env = dict(os.environ, PATH=f'{root}:{os.environ["PATH"]}', FORMULAS='example')
        subprocess.run(['bash', '-ec', script], cwd=root, env=env, check=True, capture_output=True)
        self.assertEqual(json.loads(manifest.read_text())['sha'], self.sha)

    def test_formula_create_race_verifies_winner_and_keeps_catalog_step_reachable(self):
        self.check_formula_batch()

    def test_formula_lookup_failure_continues_through_catalog_commit(self):
        self.check_formula_batch(lookup_failures='denied recovered')

    def test_formula_lookup_failure_adopts_verified_create_conflict(self):
        self.check_formula_batch(lookup_failures='raced')

    def check_formula_batch(self, lookup_failures=''):
        root = self.manifest.parent
        (root / '.github').symlink_to(ROOT / '.github', target_is_directory=True)
        (root / 'Formulas').mkdir()
        (root / 'blobs').mkdir()
        previous = root / 'Formulas/unavailable.json'
        previous.write_text('{"version": "0"}')
        denied = root / 'Formulas/denied.json'
        denied.write_text('{"version": "0"}')
        denied_blob = root / 'blobs/denied_1_arm64.pkg'
        denied_blob.write_bytes(b'unchanged stored package')
        artifacts = {
            'curl': """echo '{"versions":{"stable":"1"},"desc":"Fixture","homepage":"","dependencies":[]}'""",
            'uname': 'echo arm64',
            'brew': 'if [ "$1" = --cellar ]; then echo fixture-cellar; fi',
            'pkgbuild': 'printf "local package" > "${@: -1}"',
            'az': textwrap.dedent('''\
                import os
                import pathlib
                import sys

                action = sys.argv[3]
                name = sys.argv[sys.argv.index('--name') + 1]
                formula = name.split('_', 1)[0]
                blob = pathlib.Path('blobs') / name
                if action == 'exists':
                    pathlib.Path(f'{name}.checked').touch()
                    print(str(blob.exists()).lower())
                    sys.exit(1 if formula in os.environ['LOOKUP_FAILURES'].split() else 0)
                path = pathlib.Path(sys.argv[sys.argv.index('--file') + 1])
                if action == 'upload':
                    assert sys.argv[sys.argv.index('--overwrite') + 1] == 'false'
                    assert pathlib.Path(f'{name}.checked').is_file()
                    if formula == 'denied':
                        print('ErrorCode:AuthorizationFailure', file=sys.stderr)
                        sys.exit(1)
                    assert not blob.exists()
                    if formula in ('raced', 'unavailable'):
                        blob.write_bytes(b'concurrent winning package')
                        print('The specified blob already exists.', file=sys.stderr)
                        print('ErrorCode:BlobAlreadyExists', file=sys.stderr)
                        sys.exit(1)
                    blob.write_bytes(path.read_bytes())
                elif action == 'download':
                    pathlib.Path(f'{name}.downloaded').touch()
                    if formula == 'unavailable':
                        path.write_bytes(b'partial download')
                        sys.exit(1)
                    path.write_bytes(blob.read_bytes())
                else:
                    sys.exit(73)
                '''),
            'git': 'printf "%s\\n" "$1" >> git-steps; if [ "$1" = diff ]; then exit 1; fi',
        }
        for name, body in artifacts.items():
            command = root / name
            interpreter = sys.executable if name == 'az' else '/bin/bash'
            command.write_text(f'#!{interpreter}\n{body}\n')
            command.chmod(0o755)
        formulas = 'raced unavailable later'
        if 'denied' in lookup_failures:
            formulas = 'raced denied unavailable recovered later'
        env = dict(os.environ, PATH=f'{root}:{os.environ["PATH"]}',
                   FORMULAS=formulas, LOOKUP_FAILURES=lookup_failures)
        for name in ('Process each formula', 'Create supported_formulas.json', 'Commit and push changes'):
            script = self.formula_step(name)
            # Only the stub sees the push. Substitute GitHub expressions before Bash parses them.
            script = script.replace('${{ secrets.PAT }}', 'fixture').replace('${{ github.repository }}', 'fixture')
            result = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', script],
                                    cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            if name == 'Process each formula':
                self.assertIn('::warning::Failed to publish or verify the package for unavailable', result.stdout)
                for formula in lookup_failures.split():
                    self.assertIn(f'::warning::Could not check the stored package for {formula}', result.stdout)
                if 'denied' in lookup_failures:
                    self.assertIn('::warning::Failed to publish or verify the package for denied', result.stdout)

        expected = {'raced': b'concurrent winning package', 'later': b'local package'}
        if 'recovered' in lookup_failures:
            expected['recovered'] = b'local package'
        for formula, payload in expected.items():
            manifest = json.loads((root / f'Formulas/{formula}.json').read_text())
            self.assertEqual(manifest['sha'], hashlib.sha256(payload).hexdigest())
            self.assertEqual((root / 'blobs' / manifest['fileName']).read_bytes(), payload)
        self.assertTrue((root / 'raced_1_arm64.pkg.downloaded').is_file())
        self.assertEqual(previous.read_text(), '{"version": "0"}')
        self.assertEqual(denied.read_text(), '{"version": "0"}')
        self.assertEqual(denied_blob.read_bytes(), b'unchanged stored package')
        self.assertFalse((root / 'denied_1_arm64.pkg.downloaded').exists())
        self.assertEqual(set(json.loads((root / 'supported_formulas.json').read_text())),
                         expected.keys() | {'unavailable', 'denied'})
        self.assertIn('commit', (root / 'git-steps').read_text().splitlines())


if __name__ == '__main__':
    unittest.main()
