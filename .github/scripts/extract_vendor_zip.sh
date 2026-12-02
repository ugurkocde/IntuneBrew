#!/bin/bash
# Some valid vendor ZIPs carry trailing data beyond unzip's directory search window.
set -euo pipefail
archive=$1
destination=$2
scratch=$(mktemp -d)
make_scratch_directories_writable() {
  # Unlinking files requires write access to their parent directories.
  find -P "$scratch" -type d ! -perm -0200 -exec chmod u+w {} +
}
remove_scratch() {
  make_scratch_directories_writable || true
  rm -rf "$scratch"
}
trap remove_scratch EXIT
if ! unzip -q "$archive" -d "$scratch"; then
  echo 'Retrying ZIP extraction with the macOS streaming archive reader'
  remove_scratch
  mkdir -p "$scratch"
  tar -xf "$archive" -C "$scratch"
fi
# ditto preserves directory modes. Make even a partial copy removable by the
# caller, while preserving file modes and leaving symlink targets alone.
make_scratch_directories_writable
trap 'rm -rf "$scratch"' EXIT
ditto "$scratch" "$destination"
