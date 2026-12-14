#!/usr/bin/env bash
set -euo pipefail

bundle=$(realpath "$1")
out=$(realpath -m "$2")
version=$3
release=${4:-1}
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

src="$work/smpico-$version"
mkdir -p "$src/bundle"
cp -a "$bundle/." "$src/bundle/"
if [ -d "$repo/tools" ]; then
  mkdir -p "$src/bundle/tools"
  cp -a "$repo/tools/." "$src/bundle/tools/"
fi
install -Dm644 "$repo/packaging/rpm/smpico.desktop" "$src/smpico.desktop"
install -Dm644 "$repo/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_512.png" "$src/smpico.png"
install -Dm644 "$repo/LICENSE" "$src/LICENSE"

mkdir -p "$work/rpmbuild"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
tar -czf "$work/rpmbuild/SOURCES/smpico-$version.tar.gz" -C "$work" "smpico-$version"

rpmbuild -bb "$repo/packaging/rpm/smpico.spec" \
  --define "_topdir $work/rpmbuild" \
  --define "pkg_version $version" \
  --define "pkg_release $release"

built=$(find "$work/rpmbuild/RPMS" -type f -name '*.rpm' -print -quit)
if [ -z "$built" ]; then
  echo "rpmbuild finished without producing an rpm" >&2
  exit 1
fi
mkdir -p "$(dirname "$out")"
cp "$built" "$out"
echo "$out"
