#!/bin/bash
# Exercise the built PKG only on credential-free disposable PR test runners.
set -euo pipefail
test "${CI:-}" = true
test "${GITHUB_ACTIONS:-}" = true
test "${RUNNER_ENVIRONMENT:-}" = github-hosted
test "${RUNNER_OS:-}" = macOS
pkg=$1
requested=$2
archive=$3
test -f "$pkg"
test ! -e /Applications/logioptionsplus.app
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
feed='https://updates.optionsplus.logitechg.com/pipeline/v2/update/optionsplus5/osx/public/update.json'
curl --fail --silent --show-error --location --max-time 30 "$feed" > "$stage/before.json"
python - "$stage/before.json" "$requested" "$archive" "$pkg" <<'PY'
import hashlib, json, re, sys
feed = json.load(open(sys.argv[1]))
assert re.fullmatch(r'\d+\.\d+\.\d+', sys.argv[2]), 'Unexpected requested version'
assert feed['version'] == sys.argv[2], 'Feed changed before verification; no install'
def digest(path):
    value = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()
print(json.dumps({'verification': 'logi-pkg-before', 'requestedVersion': sys.argv[2],
                  'feedVersion': feed['version'], 'archiveSha256': digest(sys.argv[3]),
                  'packageSha256': digest(sys.argv[4])}))
PY
# Root can terminate the full installer process group; never print raw vendor logs.
sudo "$(command -v python)" - "$pkg" "$stage/vendor.log" <<'PY'
import os, signal, subprocess, sys
with open(sys.argv[2], 'wb') as log:
    proc = subprocess.Popen(['/usr/sbin/installer', '-pkg', sys.argv[1], '-target', '/'],
                            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        code = proc.wait(timeout=240)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        raise SystemExit('Logitech PKG verification exceeded 240 seconds')
    if code:
        raise SystemExit('Logitech PKG installation failed (raw log withheld)')
PY
installed=/Applications/logioptionsplus.app
codesign --verify --deep --strict -R '=anchor apple generic and certificate leaf[subject.OU] = "QED4VVPZWA"' "$installed"
curl --fail --silent --show-error --location --max-time 30 "$feed" > "$stage/after.json"
python - "$stage/after.json" "$requested" "$installed/Contents/Info.plist" <<'PY'
import json, plistlib, re, sys

def version_parts(version):
    if isinstance(version, str) and re.fullmatch(r'[0-9]+(?:\.[0-9]+){2,3}', version):
        return tuple(map(int, version.split('.')))
    return None

feed = json.load(open(sys.argv[1]))
with open(sys.argv[3], 'rb') as stream:
    app = plistlib.load(stream)
requested = version_parts(sys.argv[2])
bundle = app.get('CFBundleVersion')
short = app.get('CFBundleShortVersionString')
bundle_parts = version_parts(bundle)
short_parts = version_parts(short)
print(json.dumps({'verification': 'logi-pkg-after', 'requestedVersion': sys.argv[2],
                  'feedVersion': feed['version'], 'installedBundleVersion': bundle,
                  'installedShortVersion': short, 'installedExactTeamVerified': True,
                  'installedChannelNewer': any(parts is not None and parts > requested
                                               for parts in (bundle_parts, short_parts))}))
assert app['CFBundleIdentifier'] == 'com.logi.optionsplus', 'Installed identity differs'
assert feed['version'] == sys.argv[2], 'Feed changed during verification'
assert bundle_parts is not None and bundle_parts >= requested, 'Installed build version is invalid or older than requested'
assert short_parts is not None and short_parts >= requested, 'Installed short version is invalid or older than requested'
PY
