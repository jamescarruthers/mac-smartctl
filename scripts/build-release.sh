#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 James Carruthers
#
# Builds the release archive: a universal (Apple silicon + Intel) mac-smartctl
# with libusb built from source and linked in, zipped with the licence files.
#
#   scripts/build-release.sh [version]      ->  dist/mac-smartctl-<version>-macos-universal.zip
set -eu

LIBUSB_VERSION=1.0.30
LIBUSB_SHA256=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
MIN_MACOS=12.0

root=$(cd "$(dirname "$0")/.." && pwd)
version=${1:-$(sed -n 's/^let version = "\(.*\)"/\1/p' "$root/Sources/macsmartctl/main.swift")}
work="$root/.build/release-work"
prefix="$work/libusb"
dist="$root/dist"
name="mac-smartctl-$version-macos-universal"

mkdir -p "$work" "$dist"

if [ ! -f "$prefix/lib/libusb-1.0.a" ]; then
    tarball="$work/libusb-$LIBUSB_VERSION.tar.bz2"
    curl -fsSL -o "$tarball" \
        "https://github.com/libusb/libusb/releases/download/v$LIBUSB_VERSION/libusb-$LIBUSB_VERSION.tar.bz2"
    echo "$LIBUSB_SHA256  $tarball" | shasum -a 256 -c -
    rm -rf "$work/libusb-$LIBUSB_VERSION"
    tar -xjf "$tarball" -C "$work"
    (
        cd "$work/libusb-$LIBUSB_VERSION"
        ./configure --prefix="$prefix" --disable-shared --enable-static \
            --disable-dependency-tracking \
            CFLAGS="-O2 -arch arm64 -arch x86_64 -mmacosx-version-min=$MIN_MACOS" >/dev/null
        make -j4 install >/dev/null
    )
    cp "$work/libusb-$LIBUSB_VERSION/COPYING" "$prefix/COPYING"
fi

cd "$root"
export LIBUSB_PREFIX="$prefix"
swift build -c release --arch arm64 --arch x86_64
binary="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/mac-smartctl"

stage="$work/$name"
rm -rf "$stage" "$dist/$name.zip"
mkdir -p "$stage"
cp "$binary" "$stage/mac-smartctl"
strip -x "$stage/mac-smartctl"
codesign --force --sign - "$stage/mac-smartctl"
cp LICENSE "$stage/LICENSE"
cp "$prefix/COPYING" "$stage/LICENSE-libusb"
cat > "$stage/NOTICE" <<NOTICE
mac-smartctl $version
https://github.com/jamescarruthers/mac-smartctl

mac-smartctl is free software under the GNU General Public License, version 2
or later (see LICENSE). Its source code is at the address above.

This binary includes libusb $LIBUSB_VERSION (https://libusb.info), which is
under the GNU Lesser General Public License, version 2.1 (see LICENSE-libusb).
scripts/build-release.sh in the source tree rebuilds this binary against any
copy of libusb.

Install:
    sudo install -m 755 mac-smartctl /usr/local/bin/mac-smartctl

This binary is not signed by an identified developer. If macOS refuses to run
it after a browser download, clear the quarantine flag first:
    xattr -d com.apple.quarantine mac-smartctl
NOTICE

(cd "$work" && zip -qr "$dist/$name.zip" "$name")
(cd "$dist" && shasum -a 256 "$name.zip" > "$name.zip.sha256")
echo "$dist/$name.zip"
