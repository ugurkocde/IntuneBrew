import hashlib
import functools
import importlib.util
import json
import pathlib
import tempfile
import unittest
from unittest.mock import Mock, call, patch

from urllib3.exceptions import ProtocolError

SPEC = importlib.util.spec_from_file_location('reuse_cached_package', pathlib.Path(__file__).parents[1] / '.github/scripts/reuse_cached_package.py')
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
URL = 'https://intunebrew.blob.core.windows.net/pkg/app_2.pkg'
PAYLOAD = b'xar!' + b'fixture package content' * 4


def session_for(payload=PAYLOAD, error=None):
    response = Mock()
    response.raise_for_status.side_effect = error
    response.iter_content.return_value = [payload]
    session = Mock()
    session.get.return_value.__enter__ = Mock(return_value=response)
    session.get.return_value.__exit__ = Mock(return_value=False)
    return session


def interrupted_payload():
    yield PAYLOAD[:32]
    raise MODULE.requests.exceptions.ChunkedEncodingError('stream interrupted')


class CachedPackageTests(unittest.TestCase):
    def setUp(self):
        inspector = patch.object(MODULE, 'inspect_identity', return_value={
            'bundleId': 'example.app', 'appName': 'Example.app', 'installPath': '/Applications/Example.app'})
        self.inspect = inspector.start()
        self.addCleanup(inspector.stop)

    def immutable_fixture(self):
        sha = hashlib.sha256(PAYLOAD).hexdigest()
        url = MODULE.PACKAGE_ROOT + f'packages/{sha}/app_2.pkg'
        current = dict(version='2', homebrew_cask='app', type='app', bundleId='example.app',
                       url='https://vendor.invalid/app.zip', sha='a' * 64)
        previous = dict(current, url=url, vendor_url=current['url'], sha=sha, fileName='app_2.pkg')
        self.inspect.return_value['appVersion'] = '2'
        MODULE.record_identity(previous, self.inspect.return_value, url, sha)
        return current, previous

    def range_session(self):
        session = session_for(PAYLOAD[:28])
        response = session.get.return_value.__enter__.return_value
        response.iter_content.return_value = iter([PAYLOAD[:28]])
        response.status_code = 206
        response.headers = {'Content-Range': f'bytes 0-27/{len(PAYLOAD)}'}
        return session, response

    def test_immutable_reuse_preserves_committed_proof_and_limits_read(self):
        current, previous = self.immutable_fixture()
        current.update(description='new', bundleIdEvidence={'inspector': 'untrusted'})
        session, response = self.range_session()
        result = MODULE.update_cached_package(current, previous, previous['url'], session)
        self.assertEqual(result, dict(previous, description='new'))
        session.get.assert_called_once_with(previous['url'], headers={
            'Range': 'bytes=0-27', 'Accept-Encoding': 'identity'},
            stream=True, allow_redirects=False, timeout=(5, 10))
        response.iter_content.assert_called_once_with(28)
        self.inspect.assert_not_called()

    def test_inspector_upgrade_requires_one_full_reinspection(self):
        current, previous = self.immutable_fixture()
        with patch.object(MODULE.publish_app_package, 'PACKAGE_INSPECTOR', 'next'):
            updated = MODULE.update_cached_package(current, previous, previous['url'], session_for())
            self.assertEqual(updated['bundleIdEvidence']['inspector'], 'next')
            session, _ = self.range_session()
            self.assertEqual(MODULE.update_cached_package(current, updated, updated['url'], session), updated)
        self.inspect.assert_called_once()

    def test_incomplete_or_unbound_proof_requires_full_inspection(self):
        current, previous = self.immutable_fixture()
        proof = previous['bundleIdEvidence']
        for field in proof:
            for replacement in [dict(proof, **{field: 'wrong'}), {k: v for k, v in proof.items() if k != field}]:
                with self.subTest(field=field, missing=field not in replacement):
                    self.inspect.reset_mock()
                    prior = dict(previous, bundleIdEvidence=replacement)
                    result = MODULE.update_cached_package(current, prior, prior['url'], session_for())
                    self.assertEqual(result, previous)
                    self.inspect.assert_called_once()

    def test_legacy_and_changed_product_or_recipe_cannot_use_proof(self):
        current, previous = self.immutable_fixture()
        legacy = dict(previous, url=URL, bundleIdEvidence=dict(previous['bundleIdEvidence'], url=URL))
        for collected, prior in [(current, legacy), (dict(current, homebrew_cask='other'), previous),
                                 (dict(current, packaging_recipe='new'), previous),
                                 (dict(current, url='https://vendor.invalid/other'), previous),
                                 (current, dict(previous, bundleIdEvidence=None))]:
            self.inspect.reset_mock()
            MODULE.update_cached_package(collected, prior, prior['url'], session_for())
            self.inspect.assert_called_once()
        with self.assertRaisesRegex(ValueError, 'identity mismatch'):
            MODULE.update_cached_package(dict(current, bundleId='other'), previous, previous['url'], session_for())

    def test_invalid_range_never_accepted(self):
        current, previous = self.immutable_fixture()
        for status, content_range, data in [(200, '', PAYLOAD), (206, 'bytes 1-28/120', PAYLOAD[:28]),
                                            (206, 'bytes 0-27/120', b'xar!'),
                                            (206, 'bytes 0-27/120', b'?' * 28)]:
            session, response = self.range_session()
            response.status_code = status
            response.headers['Content-Range'] = content_range
            response.iter_content.return_value = iter([data])
            with self.assertRaises(ValueError):
                MODULE.update_cached_package(current, previous, previous['url'], session)
            if status == 200:
                response.iter_content.assert_not_called()
        self.inspect.assert_not_called()

    def test_hash_matched_package_with_wrong_identity_is_held(self):
        previous = dict(version='2', url=URL, fileName='app_2.pkg', sha=hashlib.sha256(PAYLOAD).hexdigest(),
                        bundleId='wrong.app', type='app')
        with self.assertRaisesRegex(ValueError, 'identity mismatch'):
            MODULE.update_cached_package(previous, previous, URL, session_for())
        self.inspect.assert_called_once()
        self.assertNotIn('bundleIdEvidence', previous)

    def test_changed_bytes_fail_before_inspection(self):
        previous = dict(version='2', url=URL, fileName='app_2.pkg', sha='a' * 64, bundleId='example.app')
        with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
            MODULE.update_cached_package(previous, previous, URL, session_for())
        self.inspect.assert_not_called()

    def font_fixture(self):
        checksum = hashlib.sha256(PAYLOAD).hexdigest()
        current = {'version': '2', 'type': 'app', 'bundleId': 'com.intunebrew.app',
                   'font_payload': {'source_url': 'https://vendor.invalid/font.zip',
                                    'archive_sha256': 'a' * 64, 'files': ['A.ttf']}}
        previous = {**current, 'font_payload': dict(current['font_payload']), 'sha': checksum,
                    'fileName': 'app_2.pkg', 'packaging_recipe': MODULE.FONT_RECIPE,
                    'packageIdentifier': current['bundleId'],
                    'url': 'https://intunebrew.blob.core.windows.net/pkg/fonts/app/' + checksum + '/app_2.pkg'}
        return current, previous

    def test_font_cache_reuse_hashes_whole_content_and_preserves_identity(self):
        current, previous = self.font_fixture(); session = session_for()
        result = MODULE.reuse_font_package(current, previous, 'app', session)
        self.assertEqual(result['url'], previous['url'])
        self.assertEqual(result['sha'], hashlib.sha256(PAYLOAD).hexdigest())
        self.assertEqual(result['font_payload'], current['font_payload'])
        session.get.assert_called_once_with(previous['url'], stream=True, timeout=(20, 120))
        self.assertNotIn('url', current)

    def test_font_cache_identity_changes_rebuild_without_network(self):
        for changed in ['checksum', 'files', 'recipe', 'receipt', 'version', 'legacy-url', 'missing-sha']:
            current, previous = self.font_fixture()
            if changed == 'checksum': current['font_payload']['archive_sha256'] = 'b' * 64
            elif changed == 'files': current['font_payload']['files'] = ['B.ttf']
            elif changed == 'recipe': previous['packaging_recipe'] = 'old'
            elif changed == 'receipt': previous['packageIdentifier'] = 'com.example.other'
            elif changed == 'version': previous['version'] = '1'
            elif changed == 'legacy-url': previous['url'] = URL
            else: previous['sha'] = None
            session = session_for()
            with self.subTest(changed=changed):
                self.assertIsNone(MODULE.reuse_font_package(current, previous, 'app', session))
                session.get.assert_not_called()

    def test_font_cache_corruption_and_malformed_manifest_hold(self):
        current, previous = self.font_fixture()
        for session in [session_for(b'xar!' + b'wrong' * 20), session_for(error=RuntimeError('read failed'))]:
            with self.assertRaises((ValueError, RuntimeError)):
                MODULE.reuse_font_package(current, previous, 'app', session)
        for bad in [None, {}, {'source_url': 'http://bad', 'archive_sha256': 'a' * 64, 'files': ['../bad.ttf']}]:
            broken = {**current, 'font_payload': bad}; session = session_for()
            with self.assertRaises(ValueError): MODULE.reuse_font_package(broken, previous, 'app', session)
            session.get.assert_not_called()

    def test_generic_reuse_refuses_any_font_manifest_on_either_side(self):
        current, previous = self.font_fixture()
        for left, right in [(current, {}), ({}, previous), (current, previous)]:
            session = session_for()
            with self.assertRaises(ValueError): MODULE.update_cached_package(left, right, URL, session)
            session.get.assert_not_called()

    def test_vendor_archive_hash_is_never_reused(self):
        original = {'version': '2', 'url': 'https://vendor.invalid/app.zip', 'fileName': 'app.zip', 'sha': 'a' * 64}
        current = {**original, 'type': 'app', 'bundleId': 'example.app'}
        session = session_for()
        result = MODULE.update_cached_package(current, original, URL, session)
        self.assertEqual(result['sha'], hashlib.sha256(PAYLOAD).hexdigest())
        self.assertEqual(result['url'], URL)
        self.assertEqual(current['url'], original['url'])
        session.get.assert_called_once()

    def test_known_package_hash_is_reused_instead_of_collector_hash(self):
        previous = {'version': '2', 'url': URL, 'fileName': 'app_2.pkg', 'bundleId': 'example.app',
                    'sha': hashlib.sha256(PAYLOAD).hexdigest()}
        current = {**previous, 'url': 'https://vendor.invalid/app.zip', 'sha': 'a' * 64}
        session = session_for()
        result = MODULE.update_cached_package(current, previous, URL, session)
        self.assertEqual(result['sha'], previous['sha'])
        self.assertEqual(result['bundleIdEvidence']['artifactSha256'], previous['sha'])
        self.assertEqual(result['bundleIdEvidence']['url'], URL)
        session.get.assert_called_once_with(URL, stream=True, timeout=(20, 120))

    def test_known_checksum_cannot_hide_invalid_archive(self):
        previous = {"version": "2", "url": URL, "fileName": "app_2.pkg", "sha": "b" * 64}
        with self.assertRaises(ValueError):
            MODULE.update_cached_package(previous, previous, URL, session_for(b"AppleDouble metadata" * 4))

    def test_failed_prior_publication_or_changed_version_downloads_package(self):
        previous = {'version': '1', 'url': URL.replace('_2', '_1'), 'fileName': 'app_1.pkg', 'sha': 'b' * 64}
        result = MODULE.update_cached_package({'version': '2', 'bundleId': 'example.app'}, previous, URL, session_for())
        self.assertEqual(result['sha'], hashlib.sha256(PAYLOAD).hexdigest())

    def test_invalid_or_failed_download_is_never_published(self):
        for session in [session_for(b'HTML error page'), session_for(b'xar!'), session_for(error=RuntimeError('download failed'))]:
            with self.assertRaises((ValueError, RuntimeError)):
                MODULE.update_cached_package({'version': '2'}, {}, URL, session)

    def test_full_download_retries_connection_failure(self):
        previous = {'version': '2', 'url': URL, 'fileName': 'app_2.pkg', 'bundleId': 'example.app',
                    'sha': hashlib.sha256(PAYLOAD).hexdigest()}
        session = session_for()
        response = session.get.return_value
        reset = ProtocolError('Connection aborted.', ConnectionResetError(54, 'Connection reset by peer'))
        session.get.side_effect = [MODULE.requests.exceptions.ConnectionError(reset), response]
        sleep = Mock()
        result = MODULE.update_cached_package(previous, previous, URL, session, sleep)
        self.assertEqual(result['sha'], previous['sha'])
        self.assertEqual(session.get.call_args_list, [
            call(URL, stream=True, timeout=(20, 120))
        ] * 2)
        sleep.assert_called_once_with(1)

    def test_interrupted_full_download_restarts_checksum(self):
        session = session_for()
        response = session.get.return_value.__enter__.return_value
        response.iter_content.side_effect = [interrupted_payload(), [PAYLOAD]]
        sleep = Mock()
        result = MODULE.update_cached_package({'version': '2', 'bundleId': 'example.app'}, {}, URL, session, sleep)
        self.assertEqual(result['sha'], hashlib.sha256(PAYLOAD).hexdigest())
        self.assertEqual(session.get.call_count, 2)
        self.assertEqual(session.get.return_value.__exit__.call_count, 2)
        sleep.assert_called_once_with(1)

    def test_transient_failures_are_bounded_and_do_not_mutate_manifests(self):
        current = {'version': '2', 'url': 'https://vendor.invalid/app.zip', 'sha': 'a' * 64}
        previous = {'version': '1', 'sha': 'b' * 64}
        for exception in (MODULE.requests.exceptions.ConnectionError,
                          MODULE.requests.exceptions.Timeout,
                          MODULE.requests.exceptions.ChunkedEncodingError):
            with self.subTest(exception=exception.__name__):
                error = exception('transient failure')
                session = session_for()
                session.get.side_effect = error
                sleep = Mock()
                with self.assertRaises(exception) as raised:
                    MODULE.update_cached_package(current, previous, URL, session, sleep)
                self.assertIs(raised.exception, error)
                self.assertEqual(session.get.call_count, 3)
                self.assertEqual(sleep.call_args_list, [call(1), call(2)])
                self.assertEqual(current, {'version': '2', 'url': 'https://vendor.invalid/app.zip', 'sha': 'a' * 64})
                self.assertEqual(previous, {'version': '1', 'sha': 'b' * 64})

    def test_certificate_http_and_integrity_failures_are_not_retried(self):
        sessions = [session_for(error=MODULE.requests.exceptions.SSLError('certificate failure')),
                    session_for(error=MODULE.requests.exceptions.HTTPError('403')),
                    session_for(error=MODULE.requests.exceptions.HTTPError('503')),
                    session_for(b'HTML error page'), session_for(b'xar!')]
        for session in sessions:
            with self.subTest(session=session):
                sleep = Mock()
                with self.assertRaises((MODULE.requests.exceptions.SSLError,
                                        MODULE.requests.exceptions.HTTPError, ValueError)):
                    MODULE.update_cached_package({'version': '2', 'bundleId': 'example.app'}, {}, URL, session, sleep)
                session.get.assert_called_once()
                sleep.assert_not_called()

    def test_invalid_url_never_downloads_or_retries(self):
        session, sleep = Mock(), Mock()
        with self.assertRaises(ValueError):
            MODULE.update_cached_package({}, {}, 'https://vendor.invalid/app.pkg', session, sleep)
        session.get.assert_not_called()
        sleep.assert_not_called()

    def test_failed_cli_verification_preserves_file_and_leaves_no_temporary_file(self):
        with tempfile.TemporaryDirectory() as directory:
            apps = pathlib.Path(directory) / 'Apps'
            apps.mkdir()
            manifest = apps / 'app.json'
            contents = json.dumps({'version': '2', 'url': 'https://vendor.invalid/app.zip'}) + '\n'
            manifest.write_text(contents)
            error = MODULE.requests.exceptions.ConnectionError('connection reset')
            sleep = Mock()
            verifier = functools.partial(MODULE.update_cached_package, sleep=sleep)
            with patch('sys.argv', ['reuse_cached_package.py', str(manifest), URL]), \
                    patch.object(MODULE.subprocess, 'run', return_value=Mock(returncode=1)), \
                    patch.object(MODULE.requests, 'get', side_effect=error) as get, \
                    patch.object(MODULE, 'update_cached_package', verifier):
                with self.assertRaises(MODULE.requests.exceptions.ConnectionError):
                    MODULE.main()
            self.assertEqual(get.call_count, 3)
            self.assertEqual(sleep.call_args_list, [call(1), call(2)])
            self.assertEqual(manifest.read_text(), contents)
            self.assertFalse(manifest.with_suffix('.json.tmp').exists())
