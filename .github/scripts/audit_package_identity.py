#!/usr/bin/env python3
"""Read-only macOS audit. No keys selects every active flat-URL package.

Run python .github/scripts/audit_package_identity.py [battery stillcolor ...].
Use --directory DIR for previously downloaded files named as in the catalog.
Output one JSON object per package. Any mismatch or incomplete check exits 1.
"""
import argparse
import json
from pathlib import Path
import tempfile
from urllib.request import urlopen

from publish_app_package import PACKAGE_ROOT, checksum, inspect_identity


def audit(path, data, directory):
    name = data['fileName']
    if Path(name).name != name or not name.endswith('.pkg') or not data['url'].startswith(PACKAGE_ROOT):
        raise ValueError('Not a catalog package')
    with tempfile.TemporaryDirectory() as work:
        if directory:
            package = directory / name
        else:
            package = Path(work) / 'audit.pkg'
            with urlopen(data['url'], timeout=120) as source, package.open('wb') as target:
                for block in iter(lambda: source.read(1024 * 1024), b''):
                    if target.tell() + len(block) > 8 * 1024 ** 3:
                        raise ValueError('Package exceeds size bound')
                    target.write(block)
        with package.open('rb') as source:
            if checksum(source) != data['sha'].lower():
                raise ValueError('Checksum mismatch')
        identity = inspect_identity(path.stem, package, data)
        return dict(identity, status='verified' if identity['bundleId'] == data.get('bundleId') else 'mismatch')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('keys', nargs='*')
    parser.add_argument('--directory', type=Path)
    args = parser.parse_args()
    apps = Path(__file__).resolve().parents[2] / 'Apps'
    failed = False
    for path in ([apps / (key + '.json') for key in args.keys] or sorted(apps.glob('*.json'))):
        data = json.loads(path.read_text())
        if not args.keys and (data.get('deprecated') or data['url'] != PACKAGE_ROOT + data['fileName']):
            continue
        try:
            result = audit(path, data, args.directory)
        except Exception as error:
            result = dict(status='unverified', reason=str(error))
        failed |= result['status'] != 'verified'
        print(json.dumps(dict(result, key=path.stem, catalog=data.get('bundleId'),
                              url=data['url'], sha=data.get('sha'))), flush=True)
    return int(failed)


if __name__ == '__main__':
    raise SystemExit(main())
