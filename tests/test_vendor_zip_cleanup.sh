#!/bin/bash
set -euo pipefail
zip_script=$(cd "$(dirname "$0")/.." && pwd)/.github/scripts/extract_vendor_zip.sh
fixture=$(mktemp -d)
trap 'find -P "$fixture" -type d -exec chmod u+w {} +; rm -rf "$fixture"' EXIT

signature_dir=ReadOnly.app/Contents/_CodeSignature
mkdir -p "$fixture/zip-source/$signature_dir"
printf 'fixture signature' > "$fixture/zip-source/$signature_dir/CodeResources"
chmod 444 "$fixture/zip-source/$signature_dir/CodeResources"
chmod 555 "$fixture/zip-source/ReadOnly.app" "$fixture/zip-source/ReadOnly.app/Contents" \
  "$fixture/zip-source/$signature_dir"
ln -s ReadOnly.app "$fixture/zip-source/app-link"
mkdir "$fixture/zip-scratch" "$fixture/zip-tools"
cat > "$fixture/zip-tools/mktemp" <<'SCRIPT'
#!/bin/bash
set -eu
[[ "$#" -eq 1 && "$1" == -d ]]
exec /usr/bin/mktemp -d "$TEST_ZIP_SCRATCH/tmp.XXXXXXXX"
SCRIPT
chmod +x "$fixture/zip-tools/mktemp"
(cd "$fixture/zip-source" && zip -qry "$fixture/vendor.zip" .)
run_zip() {
  PATH="$fixture/zip-tools:$PATH" TEST_ZIP_SCRATCH="$fixture/zip-scratch" bash "$zip_script" "$@"
}
assert_zip_scratch_empty() {
  test -z "$(find "$fixture/zip-scratch" -mindepth 1 -print -quit)"
}
check_zip_cleanup() {
  local destination=$1
  run_zip "$fixture/vendor.zip" "$destination"
  assert_zip_scratch_empty
  cmp "$fixture/zip-source/$signature_dir/CodeResources" "$destination/$signature_dir/CodeResources"
  [[ $(stat -f %Lp "$destination/$signature_dir") == 755 ]]
  [[ $(stat -f %Lp "$destination/$signature_dir/CodeResources") == 444 ]]
  [[ $(readlink "$destination/app-link") == ReadOnly.app ]]
  # Use the same unprivileged cleanup as the workflow.
  rm -rf "$destination"
  test ! -e "$destination"
}
check_zip_cleanup "$fixture/unzipped"

# A failed copy can leave a bundle behind before the workflow handles the error.
mkdir "$fixture/tools"
cat > "$fixture/tools/ditto" <<'SCRIPT'
#!/bin/bash
set -e
/usr/bin/ditto "$1/ReadOnly.app" "$2/ReadOnly.app"
exit 23
SCRIPT
chmod +x "$fixture/tools/ditto"
if PATH="$fixture/tools:$PATH" run_zip "$fixture/vendor.zip" "$fixture/partial"; then
  echo 'Partial copy unexpectedly succeeded' >&2
  exit 1
else
  test "$?" -eq 23
fi
assert_zip_scratch_empty
test -f "$fixture/partial/$signature_dir/CodeResources"
rm -rf "$fixture/partial"
test ! -e "$fixture/partial"

# ZIPs can contain more than 64 KiB of trailing vendor data after their directory.
dd if=/dev/zero bs=1024 count=103 >> "$fixture/vendor.zip" 2>/dev/null
check_zip_cleanup "$fixture/unzipped-trailing"
printf 'not an archive' > "$fixture/broken.zip"
if run_zip "$fixture/broken.zip" "$fixture/broken-output"; then
  echo 'Malformed ZIP unexpectedly succeeded' >&2
  exit 1
fi
assert_zip_scratch_empty
test ! -e "$fixture/broken-output"
printf 'Vendor ZIP extraction and cleanup checks passed\n'
