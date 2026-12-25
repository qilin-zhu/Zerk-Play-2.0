#!/usr/bin/env bash
# Build the Debian/Ubuntu package for Zerk Play (x86_64).
#
# Expects the Flutter Linux bundle in build/linux/x64/release/bundle and the two
# Rust receiver libraries in <repo>/rust/*/target/release. Produces
# dist/zerk-play_<version>_amd64.deb with the same installation layout CI and
# Linux users expect:
#
#   /opt/zerk-play/zerk-play        launcher script (LD_LIBRARY_PATH -> lib/)
#   /opt/zerk-play/zerk_play        Flutter executable
#   /opt/zerk-play/lib/             Flutter libs + libzerk_miplay.so + libzerk_airplay.so
#   /opt/zerk-play/data/            ICU data + flutter_assets (incl. zerk_osd.lua)
#   /usr/bin/zerk-play              symlink to the launcher
#   /usr/share/applications/cloud.zerk.play.desktop
#   /usr/share/icons/hicolor/256x256/apps/cloud.zerk.play.png
#
# Usage: linux/packaging/make-deb.sh <version, e.g. 2.11.2>
set -euo pipefail

version="${1:?usage: make-deb.sh <version>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

bundle="build/linux/x64/release/bundle"

mkdir -p dist
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pkg="$work/zerk-play_${version}_amd64"
install -d "$pkg/DEBIAN" \
  "$pkg/opt/zerk-play/lib" "$pkg/opt/zerk-play/data" \
  "$pkg/usr/bin" "$pkg/usr/share/applications" \
  "$pkg/usr/share/icons/hicolor/256x256/apps" \
  "$pkg/usr/share/doc/zerk-play"

# Flutter builds /usr/local/zerk_play, /usr/local/lib and /usr/local/data
# because the runner CMakeLists forces a fixed CMAKE_INSTALL_PREFIX. Accept a
# classic bundle dir first, then the installed /usr/local layout.
if [ -x "$bundle/zerk_play" ]; then
  base="$bundle"
elif [ -x /usr/local/zerk_play ]; then
  base="/usr/local"
else
  echo "no Flutter build output found (bundle or /usr/local)" >&2
  exit 1
fi
cp -a "$base/zerk_play" "$pkg/opt/zerk-play/zerk_play"
cp -a "$base/lib/libapp.so" "$base/lib/libflutter_linux_gtk.so" \
  "$base/lib/libscreen_retriever_linux_plugin.so" "$base/lib/libwindow_manager_plugin.so" \
  "$pkg/opt/zerk-play/lib/"
[ -d "$base/data" ] && cp -a "$base/data/." "$pkg/opt/zerk-play/data/"
[ -d "$base/lib/native_assets" ] && cp -a "$base/lib/native_assets" "$pkg/opt/zerk-play/lib/"
[ -f "$base/data/icudtl.dat" ] || { echo "missing icudtl.dat under $base/data" >&2; exit 1; }
[ -f "$pkg/opt/zerk-play/data/flutter_assets/assets/mpv/zerk_osd.lua" ] || {
  echo "missing flutter data (zerk_osd.lua)" >&2; exit 1; }


# Rust receivers: the Linux FFI loader looks next to the executable's lib/.
for lib in libzerk_miplay.so libzerk_airplay.so; do
  src="rust/${lib#libzerk_}"; src="${src%.so}_receiver/target/release/$lib"
  if [ -f "$src" ]; then
    cp -a "$src" "$pkg/opt/zerk-play/lib/$lib"
    chmod 644 "$pkg/opt/zerk-play/lib/$lib"
  fi
done

cat > "$pkg/opt/zerk-play/zerk-play" <<'EOF'
#!/bin/sh
# Zerk Play launcher: resolve exe dir so native libs in lib/ are found
HERE="$(dirname "$(readlink -f "$0")")"
export LD_LIBRARY_PATH="$HERE/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$HERE/zerk_play" "$@"
EOF
chmod 755 "$pkg/opt/zerk-play/zerk-play"

cp linux/packaging/cloud.zerk.play.desktop "$pkg/usr/share/applications/cloud.zerk.play.desktop"
cp linux/packaging/cloud.zerk.play.png "$pkg/usr/share/icons/hicolor/256x256/apps/cloud.zerk.play.png"
ln -s /opt/zerk-play/zerk-play "$pkg/usr/bin/zerk-play"

# libmpv is dlopen'ed at runtime (runner dlopen: libmpv.so.2, falling back
# to libmpv.so.1; Dart FFI: libmpv.so.2), never a NEEDED entry. libmpv2 covers
# Ubuntu 24.04+ / Debian 13+ (libmpv.so.2) and Debian 12; Ubuntu 22.04's
# libmpv-dev package (libmpv.so.1) is pulled in as the fallback for older hosts.
# Architecture:amd64 lets a 32-bit multiarch host still satisfy the dependency.
cat > "$pkg/DEBIAN/control" <<EOF
Package: zerk-play
Version: ${version}
Section: video
Priority: optional
Architecture: amd64
Maintainer: Zerk Play <noreply@github.com>
Depends: libgtk-3-0 | libgtk-3-0t64, libepoxy0, libmpv2 | libmpv1, libasound2 | libasound2t64, libglib2.0-0 | libglib2.0-0t64
Recommends: fonts-noto-cjk
Installed-Size: $(du -sk "$pkg" | cut -f1)
Description: Emby and Jellyfin client with Seerr requests
 Zerk Play is a Flutter media player for Emby and Jellyfin servers, with
 Seerr requests, DLNA / MiPlay / AirPlay casting and danmaku support.
EOF

cat > "$pkg/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = "configure" ]; then
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
  fi
fi
EOF
chmod 755 "$pkg/DEBIAN/postinst"

# /usr/bin/zerk-play is a symlink; dpkg-deb records it fine.
dpkg-deb --root-owner-group -Zxz --build "$pkg" "dist/zerk-play_${version}_amd64.deb"
sha256sum "dist/zerk-play_${version}_amd64.deb"
