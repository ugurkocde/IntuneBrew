#!/usr/bin/env python3
"""Upload a built PKG to an immutable URL before updating its working catalog."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
from urllib.parse import quote
from urllib.request import urlopen
import xml.etree.ElementTree as ET


PACKAGE_ROOT = 'https://intunebrew.blob.core.windows.net/pkg/'
# Reviewed main apps. Keep the keys in sync with update-bundle-ids.js.
EXPECTED_IDS = {
    'acronis_true_image': 'com.acronis.CyberProtectHomeOffice',
    'adobe_acrobat_reader': 'com.adobe.Reader',
    'adobe_digital_editions': 'com.adobe.adobedigitaleditions.app',
    'blurscreen': 'com.sanskar.blurscreen',
    'dingtalk': 'com.alibaba.DingTalkMac',
    'gpg_suite': 'org.gpgtools.gpgkeychain',
    'jabra_direct': 'com.jabra.directonline',
    'karabiner_elements': 'org.pqrs.Karabiner-Elements.Settings',
    'loupdeck': 'com.loupedeck.loupedeckApp',
    'omnissa_horizon_client': 'com.omnissa.horizon.client.mac',
    'simplysign_desktop': 'pl.ads.SimplySign-Desktop',
    'splashtop_business': 'com.splashtop.stb.macosx',
    'syncovery': 'com.company.Syncovery',
    'zwift': 'com.zwift.ZwiftLauncher',
}


def raise_walk_error(error):
    raise error


def app_ids(root):
    # --expand-full unpacks distribution components into <component>.pkg/Payload.
    for directory, _, files in os.walk(root, onerror=raise_walk_error):
        contents = Path(directory)
        if contents.name != 'Contents' or 'Info.plist' not in files:
            continue
        bundle = contents.parent
        if bundle.name == 'Payload':
            # Some components (Jabra Direct) install Contents directly at an .app.
            info = bundle.parent / 'PackageInfo'
            if not info.is_file() or info.is_symlink():
                continue
            location = ET.parse(info).getroot().get('install-location', '')
            if not location.rstrip('/').endswith('.app'):
                continue
        elif not bundle.name.endswith('.app'):
            continue
        plist = contents / 'Info.plist'
        if plist.is_symlink():
            raise ValueError('Unexpected Info.plist symlink')
        with plist.open('rb') as stream:
            yield plistlib.load(stream).get('CFBundleIdentifier')


class VerificationError(ValueError):
    """A reviewed package could not be verified."""


def verify(app_key, package):
    if app_key not in EXPECTED_IDS:
        return ''
    expected = EXPECTED_IDS[app_key]
    try:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'expanded'
            subprocess.run(['pkgutil', '--expand-full', package, root],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            # Finish reading every plist even if an earlier app matched.
            if not expected or expected not in set(app_ids(root)):
                raise ValueError('Missing expected application')
    except Exception as error:
        # Package tools and both plist parsers can fail in different ways.
        raise VerificationError(
            f'Cannot verify package bundle ID for {app_key} (expected {expected}).'
        ) from error
    return expected


def checksum(stream, max_size=None):
    digest = hashlib.sha256()
    size = 0
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        size += len(chunk)
        if max_size is not None and size > max_size:
            raise ValueError('Existing package is larger than the local build')
        digest.update(chunk)
    return digest.hexdigest()


def publish(package, manifest, bundle_id):
    original = manifest.read_bytes()
    data = json.loads(original)
    bundle_id = verify(manifest.stem, package) or bundle_id
    with package.open('rb') as source:
        sha = checksum(source)
    blob = f'packages/{sha}/{package.name}'
    url = PACKAGE_ROOT + quote(blob)
    result = subprocess.run(
        ['az', 'storage', 'blob', 'upload', '--container-name', 'pkg',
         '--file', str(package), '--name', blob, '--overwrite', 'false',
         '--only-show-errors', '--output', 'none'],
        capture_output=True,
    )
    if result.returncode:
        # A previous attempt or a concurrent publisher may have created this
        # address. Accept it only after verifying the complete stored payload.
        with urlopen(url, timeout=30) as existing:
            if checksum(existing, package.stat().st_size) != sha:
                raise ValueError('Existing package checksum mismatch')

    if manifest.read_bytes() != original:
        raise ValueError('Catalog entry changed during package upload')
    data.setdefault('vendor_url', data['url'])
    data.update(url=url, fileName=package.name, sha=sha)
    if bundle_id:
        data['bundleId'] = bundle_id
    with tempfile.NamedTemporaryFile(mode='w', dir=manifest.parent, delete=False) as target:
        temporary = Path(target.name)
    try:
        temporary.write_text(json.dumps(data, indent=2, ensure_ascii=False) + '\n')
        temporary.replace(manifest)
    finally:
        temporary.unlink(missing_ok=True)
    return url


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-only', metavar='APP_KEY',
                        help='Check a reviewed package without uploading or updating a manifest')
    parser.add_argument('package', type=Path)
    parser.add_argument('manifest', type=Path, nargs='?')
    parser.add_argument('bundle_id', nargs='?')
    args = parser.parse_args()
    try:
        if args.verify_only is not None:
            if args.manifest is not None or args.verify_only not in EXPECTED_IDS:
                parser.error('--verify-only requires a reviewed app key and a package')
            print(verify(args.verify_only, args.package))
            return 0
        if args.manifest is None or args.bundle_id is None:
            parser.error('publication requires a package, manifest and bundle ID')
        print(f'Package uploaded: {publish(args.package, args.manifest, args.bundle_id)}')
    except VerificationError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, ValueError):
        print('Package upload or catalog entry update failed.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
