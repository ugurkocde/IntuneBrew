import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / '.github/scripts/download_vendor.sh'

class VendorDownloadTests(unittest.TestCase):
    def test_client_fallback_replaces_partial_failed_download(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            curl = root / 'curl'
            curl.write_text('''#!/bin/bash
output=""
custom=false
while [ $# -gt 0 ]; do
  case "$1" in
    -o) output=$2; shift ;;
    --user-agent) custom=true; shift ;;
  esac
  shift
done
if [ "$custom" = true ]; then
  printf partial > "$output"
  exit 22
fi
[ ! -e "$output" ] || exit 9
printf complete > "$output"
''')
            curl.chmod(0o755)
            output = root / 'installer'
            environment = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}")
            subprocess.run(['bash', str(SCRIPT), 'https://vendor.test/app', str(output)], env=environment, check=True)
            self.assertEqual(output.read_text(), 'complete')

    def test_all_clients_failing_leaves_no_package(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            curl = root / 'curl'
            curl.write_text('#!/bin/sh\nexit 22\n')
            curl.chmod(0o755)
            output = root / 'installer'
            output.write_text('old partial download')
            environment = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}")
            result = subprocess.run(['bash', str(SCRIPT), 'https://vendor.test/app', str(output)], env=environment)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(output.exists())

    def check_file_download(self, expected=None, *, apps=(), status=0):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script_dir = root / 'checkout/.github/scripts'
            script_dir.mkdir(parents=True)
            script = shutil.copyfile(SCRIPT, script_dir / SCRIPT.name)
            source = root / 'source file'
            source.write_bytes(b'vendor test archive')
            output = root / 'installer'
            vendor_url = source.as_uri()
            if apps:
                apps_dir = root / 'checkout/Apps'
                apps_dir.mkdir()
                for index, app in enumerate(apps):
                    if isinstance(app, dict):
                        contents = json.dumps({'vendor_url': vendor_url, **app})
                    else:
                        contents = app.replace('SOURCE_URL', vendor_url)
                    (apps_dir / f'{index}.json').write_text(contents)
            command = ['bash', str(script), vendor_url, str(output)]
            if expected is not None:
                command.append(expected)
            result = subprocess.run(command, cwd=root, capture_output=True, text=True)
            self.assertEqual(result.returncode, status, result.stderr)
            if status == 0:
                self.assertEqual(output.read_bytes(), source.read_bytes())
            else:
                message = {2: 'Upstream checksum mismatch', 4: 'Upstream checksum unverifiable'}
                self.assertIn(message[status], result.stderr)
                self.assertFalse(output.exists())

    def test_matching_sha_keeps_download(self):
        digest = hashlib.sha256(b'vendor test archive').hexdigest()
        self.check_file_download(digest.upper())
        self.check_file_download(apps=[{'vendor_sha256': digest}, {'vendor_sha256': digest.upper()}])

    def test_mismatching_sha_removes_download(self):
        self.check_file_download('0' * 64, status=2)
        self.check_file_download(apps=[{'vendor_sha256': '0' * 64}], status=2)

    def test_omitted_sha_keeps_download(self):
        self.check_file_download()

    def test_conflicting_checksums_fail_closed(self):
        digest = hashlib.sha256(b'vendor test archive').hexdigest()
        self.check_file_download(apps=[{'vendor_sha256': digest}, {'vendor_sha256': '0' * 64}], status=4)

    def test_no_matching_vendor_url_keeps_download(self):
        self.check_file_download(apps=[{'vendor_url': 'https://other.test/app', 'vendor_sha256': '0' * 64}])

    def test_matching_vendor_url_without_vendor_sha_keeps_download(self):
        self.check_file_download(apps=[{'sha': '0' * 64}])

    def test_malformed_json_is_skipped(self):
        malformed = json.dumps({'vendor_url': 'SOURCE_URL', 'vendor_sha256': '0' * 64}) + '{'
        self.check_file_download(apps=[malformed])
        self.check_file_download(apps=[malformed, {'vendor_sha256': '1' * 64}], status=2)

    def test_explicit_checksum_takes_precedence(self):
        digest = hashlib.sha256(b'vendor test archive').hexdigest()
        self.check_file_download(digest, apps=[{'vendor_sha256': '0' * 64}, {'vendor_sha256': '1' * 64}])

    def test_invalid_checksums_fail_closed(self):
        self.check_file_download('', status=4)
        self.check_file_download('z' * 64, status=4)
        self.check_file_download(apps=[{'vendor_sha256': '0' * 63}], status=4)
