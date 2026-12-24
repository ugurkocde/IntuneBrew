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


def app_versions(root, expected):
    # --expand-full unpacks distribution components into <component>/Payload.
    for directory, _, files in os.walk(root, onerror=raise_walk_error):
        contents = Path(directory)
        if contents.name != 'Contents' or 'Info.plist' not in files:
            continue
        bundle = contents.parent
        # Some components (Jabra Direct) install Contents directly at an .app.
        if bundle.name != 'Payload' and not bundle.name.endswith('.app'):
            continue
        plist = contents / 'Info.plist'
        if plist.is_symlink():
            raise ValueError('Unexpected Info.plist symlink')
        with plist.open('rb') as stream:
            data = plistlib.load(stream)
        identifier = data.get('CFBundleIdentifier')
        if identifier is not None and not isinstance(identifier, str):
            raise ValueError('Invalid bundle identifier')
        if identifier == expected:
            path = installed_path(bundle, root)
            if path is not None:
                yield path, data.get('CFBundleShortVersionString')


class VerificationError(ValueError):
    """A reviewed package could not be verified."""


def installed_path(bundle, root):
    # Component names are arbitrary. Only follow expanded components, never
    # a lookalike PackageInfo/Payload inside scripts, resources or installed data.
    component = root
    for part in bundle.relative_to(root).parts:
        info = component / 'PackageInfo'
        payload = component / 'Payload'
        if info.is_symlink():
            raise ValueError('Unexpected PackageInfo symlink')
        if component != root and (not info.is_file() or not payload.is_dir() or payload.is_symlink()):
            return None
        if part == 'Payload':
            break
        if part in ('Scripts', 'Resources'):
            return None
        component /= part
    else:
        return None

    relative = bundle.relative_to(payload)
    if 'Payload' in relative.parts:
        return None
    # pkgbuild --root omits install-location for the volume root. An explicit
    # empty value is invalid and must not inherit that default.
    location = Path('/')
    if info.exists():
        location = Path(ET.parse(info).getroot().get('install-location', '/'))
    path = location / relative
    # A matching payload with an unknown destination makes selection unsafe,
    # even if another component has a valid destination.
    if not path.is_absolute() or '..' in path.parts or not path.name.endswith('.app'):
        raise ValueError('Unknown application install location')
    return path


def display_version(value):
    if not isinstance(value, str):
        return '<missing>' if value is None else '<non-string>'
    # Escape control characters and both GitHub Actions command syntaxes.
    return json.dumps(value).replace(':', r'\u003a').replace('#', r'\u0023')


def read_manifest(raw):
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise VerificationError('Invalid manifest.')
    return data


def verify(app_key, package, manifest=None):
    expected = EXPECTED_IDS[app_key]
    try:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'expanded'
            subprocess.run(['pkgutil', '--expand-full', package, root],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            # Finish reading every plist even if an earlier app matched.
            matches = list(app_versions(root, expected))
            count = len(matches)
            if app_key == 'omnissa_horizon_client':
                # Distribution selects this app. The optional Client Next preview
                # shares its ID and also installs directly in /Applications.
                main = Path('/Applications/Omnissa Horizon Client.app')
                matches = [(path, v) for path, v in matches if path == main]
                if count and not matches:
                    raise VerificationError(
                        f'Cannot verify package bundle ID for {app_key}: reviewed main app '
                        f'{main} is missing.'
                    )
            elif count > 1:
                matches = [(path, v) for path, v in matches if path.parent == Path('/Applications')]
            if count > 1 and len(matches) != 1:
                raise VerificationError(
                    f'Cannot verify package bundle ID for {app_key}: {count} apps match '
                    f'{expected}, no unique main app in /Applications.'
                )
            if not expected or not matches:
                raise ValueError('Missing expected application')
            _, version = matches[0]
    except VerificationError:
        raise
    except Exception as error:
        # Package tools and both plist parsers can fail in different ways.
        raise VerificationError(
            f'Cannot verify package bundle ID for {app_key} (expected {expected}).'
        ) from error
    catalog = manifest.get('version') if manifest is not None else None
    if not isinstance(version, str) or not version or (manifest is not None and version != catalog):
        raise VerificationError(
            f'Cannot verify version for {app_key}: catalog {display_version(catalog)}, '
            f'package {display_version(version)}.'
        )
    return version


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
    if manifest.stem in EXPECTED_IDS:
        data = read_manifest(original)
        verify(manifest.stem, package, data)
        bundle_id = EXPECTED_IDS[manifest.stem]
    else:
        data = json.loads(original)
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
                        help='Check a reviewed package against an optional manifest without uploading')
    parser.add_argument('package', type=Path)
    parser.add_argument('manifest', type=Path, nargs='?')
    parser.add_argument('bundle_id', nargs='?')
    args = parser.parse_args()
    try:
        if args.verify_only is not None:
            if args.bundle_id is not None or args.verify_only not in EXPECTED_IDS:
                parser.error('--verify-only requires a reviewed app key and a package')
            manifest = read_manifest(args.manifest.read_bytes()) if args.manifest else None
            version = verify(args.verify_only, args.package, manifest)
            print(EXPECTED_IDS[args.verify_only], display_version(version))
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
