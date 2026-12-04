#!/usr/bin/env python3
"""Return the checksum of the immutable blob used by a formula."""

import argparse
import re
from pathlib import Path
import subprocess
import sys
import tempfile

from publish_app_package import checksum


def blob_command(action, blob, path, *options):
    return subprocess.run(
        ['az', 'storage', 'blob', action, '--container-name', 'pkg',
         '--name', blob, '--file', str(path), *options,
         '--only-show-errors', '--output', 'none'],
        capture_output=True,
    )


def formula_checksum(blob, package=None):
    if package is not None:
        with package.open('rb') as source:
            sha = checksum(source)
        result = blob_command('upload', blob, package, '--overwrite', 'false')
        if result.returncode == 0:
            return sha
        if not re.search(rb'\bBlobAlreadyExists\b', result.stderr):
            raise ValueError('Formula package could not be created')

    # A concurrent publisher may have won the create. Formula names are
    # version-based, so its build can differ from ours even at the same URL.
    with tempfile.TemporaryDirectory() as directory:
        stored = Path(directory) / 'stored.pkg'
        result = blob_command('download', blob, stored)
        if result.returncode or stored.stat().st_size == 0:
            raise ValueError('Stored formula package could not be verified')
        with stored.open('rb') as source:
            return checksum(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('blob')
    parser.add_argument('--package', type=Path)
    args = parser.parse_args()
    try:
        print(formula_checksum(args.blob, args.package))
    except (OSError, ValueError):
        print('Formula package checksum could not be verified.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
