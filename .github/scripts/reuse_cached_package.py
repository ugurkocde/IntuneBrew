#!/usr/bin/env python3
"""Associate a cached PKG with its own checksum, never its vendor archive's."""
import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import tempfile
import time
import sys
from urllib.parse import quote, unquote, urlsplit

import requests

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / 'lib'))
import publish_app_package
from font_payload import FONT_RECIPE
from publish_app_package import EXPECTED_IDS, PACKAGE_ROOT, inspect_identity, record_identity
from request_sources import required_recipe, source_token


# Legacy blobs replaced by the failed run on 2026-12-03. Rebuild them
# from the collected vendor source before publishing any replacement checksum.
DRIFTED_LEGACY_PACKAGES = {'bettermouse_1.7.pkg', 'glyphs_4.2.pkg'}


def published_package_url(manifest, previous, app_key):
    """Reuse only a package already bound to this version, source, and recipe."""
    expected = EXPECTED_IDS.get(app_key)
    if expected and (previous.get('bundleId') != expected or manifest.get('bundleId') != expected):
        return None
    version = manifest.get('version')
    filename = f'{app_key}_{version}.pkg'
    sha = previous.get('sha', '')
    url = previous.get('url')
    if (previous.get('version') != version or previous.get('fileName') != filename
            or previous.get('type') != manifest.get('type')
            or source_token(previous) != source_token(manifest)
            or not isinstance(sha, str) or not re.fullmatch(r'[a-fA-F0-9]{64}', sha)):
        return None
    recipe = required_recipe(source_token(manifest))
    if recipe and previous.get('packaging_recipe') != recipe:
        return None
    source = manifest.get('url', '')
    if source.startswith(PACKAGE_ROOT):
        source = manifest.get('vendor_url')
    if not source or source != previous.get('vendor_url'):
        return None

    immutable_url = PACKAGE_ROOT + quote(f'packages/{sha.lower()}/{filename}')
    if url == immutable_url:
        return url
    if filename not in DRIFTED_LEGACY_PACKAGES and url == PACKAGE_ROOT + filename:
        return url
    return None



def font_cache_eligible(manifest, previous, app_key):
    """Not eligible means rebuild; malformed input or corrupt content means hold."""
    payload = manifest.get('font_payload')
    if (not re.fullmatch(r'[a-z0-9_]{1,64}', app_key) or manifest.get('type') != 'app'
            or not isinstance(manifest.get('version'), str)
            or not re.fullmatch(r'[0-9A-Za-z][0-9A-Za-z.+-]{0,63}', manifest['version'])
            or manifest.get('bundleId') != 'com.intunebrew.' + app_key
            or not isinstance(payload, dict) or set(payload) != {'source_url', 'archive_sha256', 'files'}):
        raise ValueError('Invalid font cache manifest')
    url = urlsplit(payload['source_url']) if isinstance(payload['source_url'], str) else None
    files = payload['files']
    if (url is None or url.scheme != 'https' or not url.hostname or url.username is not None
            or url.password is not None or url.fragment
            or not url.path.lower().endswith(('.zip', '.tar.xz', '.tar.gz', '.tgz', '.tar.bz2', '.tbz'))
            or any(c.isspace() or ord(c) < 32 for c in payload['source_url'])
            or not isinstance(payload['archive_sha256'], str)
            or not re.fullmatch(r'[0-9a-f]{64}', payload['archive_sha256'])
            or not isinstance(files, list) or not 1 <= len(files) <= 256):
        raise ValueError('Invalid font cache archive binding')
    for path in files:
        if (not isinstance(path, str) or not 1 <= len(path.split('/')) <= 8
                or not all(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9 ._+-]{0,127}', p) for p in path.split('/'))
                or not path.lower().endswith(('.ttf', '.otf'))):
            raise ValueError('Invalid font cache file path')
    if len({path.rsplit('/', 1)[-1].casefold() for path in files}) != len(files):
        raise ValueError('Ambiguous font cache basenames')
    checksum = previous.get('sha', '')
    if not isinstance(checksum, str) or not re.fullmatch(r'[0-9a-f]{64}', checksum):
        return False
    filename = app_key + '_' + manifest['version'] + '.pkg'
    expected = 'https://intunebrew.blob.core.windows.net/pkg/fonts/' + app_key + '/' + checksum + '/' + filename
    return (previous.get('font_payload') == payload and previous.get('version') == manifest['version']
            and previous.get('type') == 'app' and previous.get('packaging_recipe') == FONT_RECIPE
            and previous.get('bundleId') == previous.get('packageIdentifier') == manifest['bundleId']
            and isinstance(checksum, str) and re.fullmatch(r'[0-9a-f]{64}', checksum) is not None
            and previous.get('url') == expected and previous.get('fileName') == filename)


def reuse_font_package(manifest, previous, app_key, session=requests):
    if not font_cache_eligible(manifest, previous, app_key):
        return None
    digest = hashlib.sha256(); size = 0; prefix = b''
    with session.get(previous['url'], stream=True, timeout=(20, 120)) as response:
        response.raise_for_status()
        for chunk in response.iter_content(1024 * 1024):
            if not chunk: continue
            size += len(chunk)
            if size > 2 * 1024 ** 3: raise ValueError('Cached font package exceeds size bound')
            prefix = (prefix + chunk)[:4]; digest.update(chunk)
    if size < 28 or prefix != b'xar!' or digest.hexdigest() != previous['sha']:
        raise ValueError('Cached font package hash or archive mismatch')
    result = dict(manifest)
    for key in ['url', 'fileName', 'sha', 'packaging_recipe', 'bundleId', 'packageIdentifier']:
        result[key] = previous[key]
    result['vendor_url'] = manifest['font_payload']['source_url']
    return result


def update_cached_package(manifest, previous, package_url, session=requests, sleep=time.sleep):
    if 'font_payload' in manifest or 'font_payload' in previous:
        raise ValueError('Font manifests require the exact font cache path')
    filename = unquote(package_url.rsplit('/', 1)[-1])
    if not package_url.startswith('https://intunebrew.blob.core.windows.net/pkg/') or not filename.endswith('.pkg'):
        raise ValueError('Expected an IntuneBrew package URL.')
    for attempt in range(1, 4):
        try:
            return _verify_cached_package(manifest, previous, package_url, filename, session)
        except requests.exceptions.SSLError:
            # Certificate and hostname failures must never be retried.
            raise
        except (requests.exceptions.ConnectionError, requests.exceptions.Timeout,
                requests.exceptions.ChunkedEncodingError) as error:
            if attempt == 3:
                raise
            print(f'Transient error verifying {filename} (attempt {attempt}/3): {type(error).__name__}')
            sleep(attempt)


def reusable_app_evidence(manifest, previous, key, url):
    """Only reuse committed main-app evidence for this exact immutable build."""
    proof = previous.get('bundleIdEvidence')
    version = manifest.get('version')
    bundle = manifest.get('bundleId')
    if (not url.startswith(PACKAGE_ROOT + 'packages/')
            or published_package_url(manifest, previous, key) != url
            or not source_token(manifest) or not manifest.get('type')
            or manifest.get('packaging_recipe') != previous.get('packaging_recipe')
            or not isinstance(proof, dict)
            or proof.get('inspector') != publish_app_package.PACKAGE_INSPECTOR
            or proof.get('url') != url or proof.get('artifactSha256') != previous['sha']
            or not isinstance(version, str) or not version or proof.get('appVersion') != version
            or not isinstance(bundle, str) or not re.fullmatch(r'[A-Za-z0-9._-]{1,255}', bundle)
            or proof.get('bundleId') != bundle or previous.get('bundleId') != bundle
            or 'packageIdentifier' in proof or publish_app_package.requires_receipt(key, manifest)
            or (key == 'oversight' and bundle != 'com.objective-see.oversight')):
        return False
    path = proof.get('installPath')
    if not isinstance(path, str) or not path.startswith('/') or not path.endswith('.app'):
        return False
    app = pathlib.PurePosixPath(path)
    return (proof.get('appName') == app.name and '..' not in app.parts
            and not any(parent.suffix.lower() == '.app' for parent in app.parents)
            and (key != 'omnissa_horizon_client' or path == '/Applications/Omnissa Horizon Client.app'))


def check_package_header(url, session):
    # Azure Blob supports byte ranges. Never follow redirects or consume an
    # unbounded body if the server ignores the range.
    with session.get(url, headers={'Range': 'bytes=0-27', 'Accept-Encoding': 'identity'},
                     stream=True, allow_redirects=False, timeout=(5, 10)) as response:
        response.raise_for_status()
        match = re.fullmatch(r'bytes 0-27/([0-9]+)', response.headers.get('Content-Range', ''))
        if (response.status_code != 206 or not match or not 28 <= int(match[1]) <= 8 * 1024 ** 3
                or response.headers.get('Content-Encoding', 'identity') != 'identity'):
            raise ValueError('Invalid cached package range')
        header = next(response.iter_content(28), b'')
        if len(header) != 28 or not header.startswith(b'xar!'):
            raise ValueError('Cached artifact is not a PKG archive.')


def _verify_cached_package(manifest, previous, package_url, filename, session):
    # Only a checksum already published for this exact package is reusable.
    checksum = previous.get('sha', '')
    trusted = (previous.get('url') == package_url and previous.get('fileName') == filename
               and previous.get('version') == manifest.get('version')
               and isinstance(checksum, str) and re.fullmatch(r'[a-fA-F0-9]{64}', checksum))
    suffix = f"_{manifest['version']}.pkg"
    if not filename.endswith(suffix):
        raise ValueError('Package name does not match version')
    key = filename[:-len(suffix)]
    if trusted and reusable_app_evidence(manifest, previous, key, package_url):
        check_package_header(package_url, session)
        return dict(manifest, url=package_url, fileName=filename, sha=checksum,
                    vendor_url=previous['vendor_url'], bundleIdEvidence=dict(previous['bundleIdEvidence']))

    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory() as directory:
        package = pathlib.Path(directory) / 'cached.pkg'
        with session.get(package_url, stream=True, timeout=(20, 120)) as response, package.open('wb') as target:
            response.raise_for_status()
            for chunk in response.iter_content(1024 * 1024):
                if target.tell() + len(chunk) > 8 * 1024 ** 3:
                    raise ValueError('Cached package exceeds size bound')
                digest.update(chunk)
                target.write(chunk)
        with package.open('rb') as source:
            if package.stat().st_size < 28 or source.read(4) != b'xar!':
                raise ValueError('Cached artifact is not a PKG archive.')
        actual = digest.hexdigest()
        if package_url.startswith(PACKAGE_ROOT + 'packages/') and package_url != (
                PACKAGE_ROOT + quote(f'packages/{actual}/{filename}')):
            raise ValueError('Package content address mismatch')
        if trusted and actual != checksum.lower():
            raise ValueError('Cached package checksum mismatch')
        checksum = actual
        identity = inspect_identity(key, package, manifest)
        if identity['bundleId'] != manifest.get('bundleId') or (
                trusted and identity['bundleId'] != previous.get('bundleId')):
            raise ValueError(f"Package identity mismatch: {identity['bundleId']}")
    result = dict(manifest)
    result.update(url=package_url, fileName=filename, sha=checksum)
    record_identity(result, identity, package_url, checksum)
    if not result.get('vendor_url') and manifest.get('url') != package_url:
        result['vendor_url'] = manifest.get('url')
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('manifest', type=pathlib.Path)
    parser.add_argument('package_url', nargs='?')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--font', action='store_true')
    mode.add_argument('--published', action='store_true')
    args = parser.parse_args()
    path = args.manifest.resolve()
    repository = path.parent.parent
    previous_result = subprocess.run(['git', '-C', str(repository), 'show', f'HEAD:Apps/{path.name}'], capture_output=True)
    previous = json.loads(previous_result.stdout) if previous_result.returncode == 0 else {}
    current = json.loads(path.read_text())
    if args.font:
        if args.package_url is not None: parser.error('Font mode has no package URL argument')
        updated = reuse_font_package(current, previous, path.stem)
        if updated is None:
            return 10
    else:
        package_url = args.package_url
        if args.published:
            if package_url is not None: parser.error('Published mode has no package URL argument')
            package_url = published_package_url(current, previous, path.stem)
            if package_url is None:
                return 10
        elif package_url is None:
            parser.error('Package URL is required')
        if unquote(package_url.rsplit('/', 1)[-1]) != f"{path.stem}_{current['version']}.pkg":
            raise ValueError('Cached package does not match manifest key and version')
        try:
            updated = update_cached_package(current, previous, package_url)
        except requests.HTTPError as error:
            if args.published and error.response is not None and error.response.status_code == 404:
                return 10
            raise
    temporary = path.with_suffix('.json.tmp')
    temporary.write_text(json.dumps(updated, indent=2) + '\n')
    temporary.replace(path)
    print(f'Cached package verified for {path.stem}.')


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception:
        print('Cached package verification failed; catalog entry held.', file=sys.stderr)
        raise SystemExit(1)
