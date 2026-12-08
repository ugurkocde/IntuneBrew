import hashlib
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import requests

SCRIPTS = Path(__file__).resolve().parents[1] / '.github/scripts'
sys.path.insert(0, str(SCRIPTS))
import collect_fontagent as fontagent
import pending_requests


class _AdapterStub:
    def __init__(self, response):
        self.response = response
        self.calls = []

    def send(self, request, **kwargs):
        self.calls.append((request, kwargs))
        return self.response


class _UnreadBodyResponse:
    """Fake response whose body access fails the test if anything buffers it."""

    def __init__(self, status_code, headers):
        self.status_code = status_code
        self.headers = headers
        self.closed = False
        self.raw = Mock()
        self.raw.read.side_effect = AssertionError("redirect body must not be read")

    @property
    def content(self):
        raise AssertionError("redirect body .content must not be accessed")

    @property
    def text(self):
        raise AssertionError("redirect body .text must not be accessed")

    def iter_content(self, *args, **kwargs):
        raise AssertionError("redirect body iter_content must not be called")

    def raise_for_status(self):
        if 400 <= self.status_code < 600:
            raise requests.HTTPError(f"HTTP {self.status_code}", response=self)

    def close(self):
        self.closed = True


def _patch_adapter(response):
    adapter = _AdapterStub(response)
    return adapter, patch.object(fontagent.requests.Session, 'get_adapter', return_value=adapter)


class FontAgentTests(unittest.TestCase):
    def test_html_response_is_rejected_without_reading_or_mounting(self):
        response = Mock(status_code=200, headers={'Content-Type': 'Text/HTML; charset=UTF-8'})
        adapter, patch_adapter = _patch_adapter(response)
        with patch_adapter, patch.object(fontagent, 'inspect_installer') as inspect:
            with self.assertRaisesRegex(ValueError, 'vendor source unavailable: received text/html'):
                fontagent.collect()
        self.assertEqual(len(adapter.calls), 1)
        self.assertTrue(adapter.calls[0][1]['stream'])
        self.assertEqual(adapter.calls[0][1]['timeout'], (30, 120))
        response.iter_content.assert_not_called()
        response.close.assert_called_once()
        inspect.assert_not_called()

    def test_non_dmg_bodies_are_rejected_before_mounting(self):
        for body in (b'', b'PK\x03\x04', b'<html>' + b' ' * 512, b'koly' + b'\x00' * 512):
            with self.subTest(body=body[:8]):
                response = Mock(status_code=200, headers={'Content-Type': 'application/octet-stream'})
                response.iter_content.return_value = iter([body])
                _, patch_adapter = _patch_adapter(response)
                with patch_adapter, patch.object(fontagent, 'inspect_installer') as inspect:
                    with self.assertRaisesRegex(ValueError, 'download has no UDIF DMG trailer'):
                        fontagent.collect()
                response.close.assert_called_once()
                inspect.assert_not_called()

    def test_redirect_is_rejected_without_buffering_body_or_mounting(self):
        for status in (301, 302, 303, 307, 308):
            with self.subTest(status=status):
                response = _UnreadBodyResponse(status, {'Location': 'https://store.insidersoftware.com/'})
                adapter, patch_adapter = _patch_adapter(response)
                with patch_adapter, patch.object(fontagent, 'inspect_installer') as inspect:
                    with self.assertRaisesRegex(ValueError, f'vendor source unavailable: expected HTTP 200, got {status}'):
                        fontagent.collect()
                self.assertEqual(len(adapter.calls), 1)
                self.assertTrue(adapter.calls[0][1]['stream'])
                self.assertTrue(response.closed)
                inspect.assert_not_called()

    def test_http_error_closes_response_without_reading_body(self):
        response = _UnreadBodyResponse(503, {'Content-Type': 'text/plain'})
        _, patch_adapter = _patch_adapter(response)
        with patch_adapter, patch.object(fontagent, 'inspect_installer') as inspect:
            with self.assertRaises(requests.HTTPError):
                fontagent.collect()
        self.assertTrue(response.closed)
        inspect.assert_not_called()

    def test_oversized_download_is_rejected_before_mounting(self):
        response = Mock(status_code=200, headers={'Content-Type': 'application/octet-stream'})
        chunk = b'\x00' * (1024 * 1024)
        response.iter_content.return_value = (chunk for _ in range(2049))
        _, patch_adapter = _patch_adapter(response)
        with patch_adapter, patch.object(fontagent, 'inspect_installer') as inspect:
            with self.assertRaisesRegex(ValueError, 'exceeds the download limit'):
                fontagent.collect()
        response.close.assert_called_once()
        inspect.assert_not_called()

    def test_valid_dmg_writes_metadata_and_closes_response(self):
        payload = b'x' * 64 + b'koly' + b'\x00' * 508
        response = Mock(status_code=200, headers={'Content-Type': 'application/octet-stream'})
        response.iter_content.return_value = iter([payload])
        _, patch_adapter = _patch_adapter(response)
        previous = os.getcwd()
        with tempfile.TemporaryDirectory() as root:
            try:
                os.chdir(root)
                with patch_adapter, patch.object(fontagent, 'inspect_installer', return_value='10.2.9') as inspect:
                    fontagent.collect()
                written = json.loads(Path('Apps/fontagent.json').read_text())
                self.assertEqual(written['version'], '10.2.9')
                self.assertEqual(written['sha'], hashlib.sha256(payload).hexdigest())
                self.assertEqual(written['url'], fontagent.SOURCE)
                self.assertEqual(written['bundleId'], fontagent.BUNDLE_ID)
                response.close.assert_called_once()
                inspect.assert_called_once()
            finally:
                os.chdir(previous)

    def test_reads_main_app_not_uninstaller_or_plugin(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'fontagentinstall.pkg/Payload/Applications/FontAgent 10'
            for name, bundle, version in [('FontAgent', fontagent.BUNDLE_ID, '10.2.9'),
                                           ('Uninstaller', 'com.insider.uninstaller', '1.0')]:
                plist = path / f'{name}.app/Contents/Info.plist'
                plist.parent.mkdir(parents=True)
                plist.write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle, 'CFBundleShortVersionString': version}))
            self.assertEqual(fontagent.read_metadata(root), '10.2.9')
            plist = path / 'FontAgent.app/Contents/Info.plist'
            plist.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'wrong', 'CFBundleShortVersionString': '10.2.9'}))
            with self.assertRaises(ValueError):
                fontagent.read_metadata(root)

    def test_missing_payload_fails(self):
        with tempfile.TemporaryDirectory() as root:
            with self.assertRaises(ValueError):
                fontagent.read_metadata(root)

    def test_request_only_resolves_after_vendor_pkg_is_published(self):
        previous = os.getcwd()
        with tempfile.TemporaryDirectory() as root:
            try:
                os.chdir(root)
                Path('Apps').mkdir()
                Path('supported_apps.json').write_text(json.dumps({'fontagent': 'catalog-entry'}))
                path = Path('Apps/fontagent.json')
                data = {'name': 'FontAgent', 'custom_source': 'fontagent', 'version': '10.2.9',
                        'type': 'pkg_in_dmg', 'url': fontagent.SOURCE, 'fileName': 'FontAgent.dmg', 'sha': 'a' * 64}
                path.write_text(json.dumps(data))
                self.assertEqual(pending_requests.catalog_entries(), {})
                data.update(url='https://intunebrew.blob.core.windows.net/pkg/fontagent_10.2.9.pkg',
                            fileName='fontagent_10.2.9.pkg')
                path.write_text(json.dumps(data))
                self.assertIn('fontagent', pending_requests.catalog_entries())
            finally:
                os.chdir(previous)
