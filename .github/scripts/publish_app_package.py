#!/usr/bin/env python3
"""Upload a built PKG to an immutable URL before updating its working catalog."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import quote
from urllib.request import urlopen


PACKAGE_ROOT = 'https://intunebrew.blob.core.windows.net/pkg/'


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
    parser.add_argument('package', type=Path)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('bundle_id')
    args = parser.parse_args()
    try:
        print(f'Package uploaded: {publish(args.package, args.manifest, args.bundle_id)}')
    except (OSError, ValueError):
        print('Package upload or catalog entry update failed.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
