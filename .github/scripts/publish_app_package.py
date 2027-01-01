#!/usr/bin/env python3
"""Upload a built PKG to an immutable URL before updating its working catalog."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
from urllib.parse import quote
from urllib.request import urlopen
import xml.etree.ElementTree as ET


PACKAGE_ROOT = 'https://intunebrew.blob.core.windows.net/pkg/'
# Bump when changing which payload identities are accepted. Keep the
# concurrent catalog merge guard in commit_catalog.py in sync.
PACKAGE_INSPECTOR = 'pkgutil-v1'
# Reviewed main apps. Keep the keys in sync with update-bundle-ids.js.
EXPECTED_IDS = {
    'acronis_true_image': 'com.acronis.CyberProtectHomeOffice',
    'adobe_acrobat_pro_dc': 'com.adobe.Acrobat.Pro',
    'amazon_workspaces': 'com.amazon.workspaces',
    'aws_client_vpn': 'com.amazonaws.acvc.osx',
    'crashplan': 'com.crashplan.desktop',
    'fontagent': 'com.insidersoftware.v9.fontagent',
    'freefilesync': 'org.freefilesync.FreeFileSync',
    'nota_gyazo_gif': 'com.gyazo.mac',
    'adobe_acrobat_reader': 'com.adobe.Reader',
    'castr': 'com.todesktop.210610elr9v3cm6',
    'copilot_for_xcode': 'com.intii.CopilotForXcode',
    'locationsimulator': 'de.davidklopp.locationsimulator',
    'medis': 'li.zihua.medis2',
    'grids': 'com.thinktimecreations.Grids',
    'overflow': 'com.stuntsoftware.Overflow3',
    'memory_tracker_by_timely': 'com.timeapp.devlpmp.Timely-Mac-Tracker',
    'prizmo': 'com.creaceed.prizmo2',
    'scrivener': 'com.literatureandlatte.scrivener3',
    'subethaedit': 'de.codingmonkeys.SubEthaEdit.MacFULL',
    'the_unarchiver': 'com.macpaw.site.theunarchiver',
    'tripmode': 'ch.tripmode.TripMode',
    'wacom_tablet': 'com.wacom.WacomCenter',
    'monotype_desktop_app': 'com.monotype.monotype-fonts',
    'iconjar': 'com.iconjar.iconjar2',
    'battery': 'co.palokaj.battery',
    'stillcolor': 'com.makkuk.Stillcolor',
    'wordservice': 'org.grunenberg.WordService',
    'notesollama': 'app.smallest.NotesOllama',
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
        try:
            with plist.open('rb') as stream:
                data = plistlib.load(stream)
        except plistlib.InvalidFileException:
            # Some vendors ship an OpenStep plist. Let the native macOS parser
            # convert it in memory, without modifying the expanded payload.
            converted = subprocess.run(
                ['/usr/bin/plutil', '-convert', 'xml1', '-o', '-', plist],
                check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=15)
            data = plistlib.loads(converted.stdout)
        if not isinstance(data, dict):
            raise ValueError('Invalid application plist')
        identifier = data.get('CFBundleIdentifier')
        if identifier is not None and not isinstance(identifier, str):
            raise ValueError('Invalid bundle identifier')
        if expected is None or identifier == expected:
            path = installed_path(bundle, root)
            if path is None or any(parent.suffix.lower() == '.app' for parent in path.parents):
                continue
            yield path, identifier, data.get('CFBundleShortVersionString')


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


def require_version(app_key, version, manifest):
    catalog = manifest.get('version') if manifest is not None else None
    if not isinstance(version, str) or not version or (manifest is not None and version != catalog):
        raise VerificationError(
            f'Cannot verify version for {app_key}: catalog {display_version(catalog)}, '
            f'package {display_version(version)}.'
        )


def verify(app_key, package, manifest=None, *, include_path=False):
    expected = EXPECTED_IDS[app_key]
    try:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'expanded'
            subprocess.run(['pkgutil', '--expand-full', package, root],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
            # Finish reading every plist even if an earlier app matched.
            matches = [(path, version) for path, _, version in app_versions(root, expected)]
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
            selected, version = matches[0]
    except VerificationError:
        raise
    except Exception as error:
        # Package tools and both plist parsers can fail in different ways.
        raise VerificationError(
            f'Cannot verify package bundle ID for {app_key} (expected {expected}).'
        ) from error
    require_version(app_key, version, manifest)
    return (selected, version) if include_path else version


def checksum(stream, max_size=None):
    digest = hashlib.sha256()
    size = 0
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        size += len(chunk)
        if max_size is not None and size > max_size:
            raise ValueError('Existing package is larger than the local build')
        digest.update(chunk)
    return digest.hexdigest()


def requires_receipt(app_key, manifest):
    # Reviewed main apps such as FreeFileSync also carry packageIdentifier.
    return app_key in ('logitech_options', 'vagrant') or (
        app_key not in EXPECTED_IDS and 'packageIdentifier' in manifest)


def receipt_identity(app_key, details, manifest, bundle_id):
    if details.tag != 'pkg-info':
        raise VerificationError('Invalid package receipt')
    version = details.get('version')
    require_version(app_key, version, manifest)
    return {'packageIdentifier': details.get('identifier'), 'packageVersion': version,
            'bundleId': bundle_id}


def inspect_identity(app_key, package, manifest):
    """Read the built payload. Never select a helper by filename length or scan order."""
    if app_key in EXPECTED_IDS:
        path, version = verify(app_key, package, manifest, include_path=True)
        return {'appName': path.name, 'installPath': str(path), 'bundleId': EXPECTED_IDS[app_key],
                'appVersion': version}

    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory) / 'expanded'
        subprocess.run(['pkgutil', '--expand-full', package, root], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
        info = root / 'PackageInfo'
        details = ET.parse(info).getroot() if info.is_file() and not info.is_symlink() else None
        receipt = details.get('identifier') if details is not None else None
        # This wrapper runs the vendor installer at install time. Its embedded
        # installer is not the installed app. Preserve the reviewed recipe ID.
        if app_key == 'logitech_options':
            if (manifest.get('packaging_recipe') != 'logi-options-silent-v1'
                    or receipt != 'com.intunebrew.logitech_options'
                    or [(path, identifier) for path, identifier, _ in app_versions(root, None)] != [
                        (Path('/usr/local/lib/intunebrew/logitech_options/logioptionsplus_installer.app'),
                         'com.logi.optionsplus.installer')]):
                raise VerificationError('Unrecognized Logitech installer recipe')
            return receipt_identity(app_key, details, manifest, 'com.logi.optionsplus')

        apps = list(app_versions(root, None))
        if apps and requires_receipt(app_key, manifest):
            raise VerificationError('Unexpected main app in receipt-only package')
        if not apps:
            # CLI and receipt-only packages have no application plist.
            # Vagrant distributes its CLI in one referenced component. The
            # distribution itself has no PackageInfo at its root.
            if app_key == 'vagrant':
                component = root / 'core.pkg'
                metadata = component / 'PackageInfo'
                distribution = root / 'Distribution'
                if (component.is_symlink() or metadata.is_symlink() or distribution.is_symlink()
                        or not metadata.is_file() or not distribution.is_file()):
                    raise VerificationError('Missing Vagrant component')
                details = ET.parse(metadata).getroot()
                refs = list(ET.parse(distribution).getroot().iter('pkg-ref'))
                receipt = details.get('identifier')
                if (receipt != 'com.vagrant.vagrant' or receipt != manifest.get('bundleId')
                        or {ref.get('id') for ref in refs} != {receipt}
                        or {ref.text.strip().lstrip('#') for ref in refs if (ref.text or '').strip()} != {'core.pkg'}):
                    raise VerificationError('Unrecognized Vagrant package or version')
                return receipt_identity(app_key, details, manifest, receipt)
            if receipt and receipt == manifest.get('bundleId') and (
                    receipt == manifest.get('packageIdentifier')
                    or manifest.get('type') in ('pkg_in_pkg', 'pkg_in_dmg')):
                return receipt_identity(app_key, details, manifest, receipt)
            raise VerificationError('No main app or matching package receipt')
        if len(apps) != 1:
            raise VerificationError(f'{len(apps)} main apps require a reviewed selection')
        path, identifier, version = apps[0]
        if app_key == 'oversight' and identifier != 'com.objective-see.oversight':
            raise VerificationError('OverSight package contains the installer instead of the main app')
        if not isinstance(identifier, str) or not re.fullmatch(r'[A-Za-z0-9._-]{1,255}', identifier):
            raise VerificationError('Invalid or missing main app identifier')
        require_version(app_key, version, manifest)
        return {'appName': path.name, 'installPath': str(path), 'bundleId': identifier,
                'appVersion': version}


def record_identity(data, identity, url, sha):
    data['bundleId'] = identity['bundleId']
    data['bundleIdEvidence'] = dict(identity, inspector=PACKAGE_INSPECTOR, url=url, artifactSha256=sha)


def publish(package, manifest, bundle_id):
    original = manifest.read_bytes()
    data = read_manifest(original)
    identity = inspect_identity(manifest.stem, package, data)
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
    record_identity(data, identity, url, sha)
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
    except (OSError, ValueError, subprocess.SubprocessError, ET.ParseError, plistlib.InvalidFileException):
        print('Package upload or catalog entry update failed.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
