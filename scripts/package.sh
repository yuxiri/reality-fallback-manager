#!/usr/bin/env bash
set -euo pipefail
umask 022
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
out=${1:-"$base/build"}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
name=reality-fallback-manager
mkdir "$stage/$name"
cp -R -- "$base"/{VERSION,rfm.sh,install.sh,uninstall.sh,lib,config,templates,systemd,scripts,tests,docs,.github,.gitattributes,.gitignore,README.md,README_EN.md,CHANGELOG.md,SECURITY.md,LICENSE} "$stage/$name/"
find "$stage" -type d -name __pycache__ -exec rm -rf -- {} +
find "$stage/$name" -type d -exec chmod 0755 {} +
find "$stage/$name" -type f -exec chmod 0644 {} +
find "$stage/$name" -type f -name '*.sh' -exec chmod 0755 {} +
archive="$out/$name.tar.gz"
tar --sort=name --format=gnu --mtime="@${SOURCE_DATE_EPOCH:-0}" --owner=0 --group=0 --numeric-owner \
    -C "$stage" -cf - "$name" | gzip -n > "$archive"
(cd -- "$out" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
printf '%s\n' "$archive" "$archive.sha256"
