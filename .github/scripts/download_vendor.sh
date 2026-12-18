#!/bin/bash
# Public vendor CDNs differ in which ordinary download clients they accept.
set -euo pipefail
url=$1
output=$2
if [ "$#" -ge 3 ]; then
  expected_sha256=$3
  if ! [[ "$expected_sha256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "Upstream checksum unverifiable" >&2
    exit 4
  fi
else
  script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  if ! expected_sha256=$(python3 - "$script_directory/../../Apps" "$url" <<'PY'
import json
from pathlib import Path
import re
import sys

apps, vendor_url = sys.argv[1:]
checksums = set()
for path in Path(apps).glob("*.json"):
    try:
        entry = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        continue
    if not isinstance(entry, dict) or entry.get("vendor_url") != vendor_url or "vendor_sha256" not in entry:
        continue
    checksum = entry["vendor_sha256"]
    if not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", checksum):
        sys.exit(4)
    checksums.add(checksum.lower())
    if len(checksums) > 1:
        sys.exit(4)

print(next(iter(checksums), ""))
PY
  ); then
    echo "Upstream checksum unverifiable" >&2
    exit 4
  fi
fi

for user_agent in 'Mozilla/5.0' ''; do
  args=(-f -L --retry 3 --connect-timeout 30 --max-time 600 -o "$output")
  if [ -n "$user_agent" ]; then args+=(--user-agent "$user_agent"); fi
  if curl "${args[@]}" "$url"; then
    if [ -n "$expected_sha256" ]; then
      if ! actual_sha256=$(shasum -a 256 < "$output"); then
        rm -f "$output"
        echo "Could not calculate upstream checksum" >&2
        exit 3
      fi
      shopt -s nocasematch
      if [[ "${actual_sha256%% *}" != "$expected_sha256" ]]; then
        rm -f "$output"
        echo "Upstream checksum mismatch" >&2
        exit 2
      fi
    fi
    exit 0
  fi
  rm -f "$output"
done
exit 1
