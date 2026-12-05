#!/bin/bash
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/.github/scripts/extract_nested_dmg.sh
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/source/Example.app/Contents" "$fixture/extracted/nested"
printf 'fixture payload' > "$fixture/source/Example.app/Contents/example"
hdiutil create -quiet -srcfolder "$fixture/source" -format UDZO "$fixture/extracted/nested/vendor.dmg"
# A raw vendor DMG can be downloaded without a .dmg extension and reported by
# file(1) as zlib compressed. Stage it through the same extractor as the build.
udif_script="$(dirname "$script")/is_udif_dmg.sh"
cp "$fixture/extracted/nested/vendor.dmg" "$fixture/vendor.download"
bash "$udif_script" "$fixture/vendor.download"
mkdir "$fixture/raw-extracted"
mv "$fixture/vendor.download" "$fixture/raw-extracted/vendor.dmg"
bash "$script" "$fixture/raw-extracted"
cmp "$fixture/source/Example.app/Contents/example" "$fixture/raw-extracted/Example.app/Contents/example"
printf 'koly' > "$fixture/truncated.download"
if bash "$udif_script" "$fixture/truncated.download"; then
  echo 'Truncated UDIF trailer unexpectedly accepted' >&2
  exit 1
fi
bash "$script" "$fixture/extracted"
cmp "$fixture/source/Example.app/Contents/example" "$fixture/extracted/Example.app/Contents/example"
# An already extracted application takes precedence over a malformed nested image.
printf 'invalid image' > "$fixture/extracted/nested/vendor.dmg"
bash "$script" "$fixture/extracted"
rm -rf "$fixture/extracted/Example.app"
if bash "$script" "$fixture/extracted"; then
  echo 'Malformed disk image unexpectedly succeeded' >&2
  exit 1
fi
printf 'Nested DMG extraction checks passed\n'

# Stub mounting to make the directory permissions independent of the DMG filesystem.
(
  hdiutil() {
    case "$1" in
      attach)
        local mount_dir="${@: -1}"
        mkdir "$mount_dir/$blocked_dir"
        chmod 000 "$mount_dir/$blocked_dir"
        if [ -n "$fixture_payload" ]; then
          mkdir "$mount_dir/$fixture_payload"
        fi
        ;;
      detach)
        chmod 700 "$2/$blocked_dir"
        rmdir "$2/$blocked_dir"
        if [ -n "$fixture_payload" ]; then
          rmdir "$2/$fixture_payload"
        fi
        ;;
    esac
  }
  export -f hdiutil
  mkdir "$fixture/permissions"
  touch "$fixture/permissions/vendor.dmg"
  blocked_dir=.Trashes fixture_payload=Example.app bash "$script" "$fixture/permissions"
  rmdir "$fixture/permissions/Example.app"
  blocked_dir=.Spotlight-V100 fixture_payload=Example.pkg bash "$script" "$fixture/permissions"
  rmdir "$fixture/permissions/Example.pkg"

  if blocked_dir=.fseventsd fixture_payload= bash "$script" "$fixture/permissions" 2>"$fixture/discovery-error"; then
    echo 'Disk image without a payload unexpectedly succeeded' >&2
    exit 1
  fi
  grep -Fxq 'Nested disk image contains no app or installer package' "$fixture/discovery-error"

  if blocked_dir=restricted fixture_payload= bash "$script" "$fixture/permissions" 2>"$fixture/discovery-error"; then
    echo 'Unreadable non-metadata directory unexpectedly succeeded' >&2
    exit 1
  fi
  grep -Eq '^find: .*restricted: Permission denied$' "$fixture/discovery-error"
)
printf 'Nested DMG permission checks passed\n'

# ZIPs can contain more than 64 KiB of trailing vendor data after their directory.
zip_script="$(dirname "$script")/extract_vendor_zip.sh"
(cd "$fixture/source" && zip -qr "$fixture/vendor.zip" .)
if bash "$udif_script" "$fixture/vendor.zip"; then
  echo 'ZIP unexpectedly routed through DMG extraction' >&2
  exit 1
fi
dd if=/dev/zero bs=1024 count=103 >> "$fixture/vendor.zip" 2>/dev/null
bash "$zip_script" "$fixture/vendor.zip" "$fixture/unzipped"
cmp "$fixture/source/Example.app/Contents/example" "$fixture/unzipped/Example.app/Contents/example"
printf 'not an archive' > "$fixture/broken.zip"
if bash "$zip_script" "$fixture/broken.zip" "$fixture/broken-output"; then
  echo 'Malformed ZIP unexpectedly succeeded' >&2
  exit 1
fi

bash "$(dirname "$0")/test_vendor_zip_cleanup.sh"
