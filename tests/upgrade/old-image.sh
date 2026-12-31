#!/usr/bin/env bash
# Copyright 2026 Supa Cudy contributors
# SPDX-License-Identifier: Apache-2.0
#
# Builds the emulator image of a released version from its tag, once: a
# release does not change, so the image is kept in out/upgrade/.
#
#   tests/upgrade/old-image.sh TAG          prints the path of the image
#   tests/upgrade/old-image.sh --save TAG   keeps the current image as TAG's,
#                                           right after releasing it

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SAVE=""
if [ "$1" = --save ]; then
	SAVE=1
	shift
fi
TAG="$1"
DIR="$ROOT/out/upgrade"
IMAGE="$DIR/$TAG.img.gz"

# The image holds the public half of the emulator's SSH key.
KEY="$ROOT/out/emulator/id_ed25519"
[ -f "$KEY" ] || { echo "No emulator key. Run: scripts/emulator.sh build" >&2; exit 1; }
if [ -f "$IMAGE" ] && cmp -s "$KEY.pub" "$DIR/$TAG.pub"; then
	echo "$IMAGE"
	exit 0
fi

if [ -n "$SAVE" ]; then
	if ! git -C "$ROOT" diff --quiet "$TAG" -- packages profiles emulator config scripts ||
		! "$ROOT/scripts/build-image.sh" --check emulator >/dev/null; then
		echo "The current emulator image was not built from $TAG." >&2
		exit 1
	fi
	mkdir -p "$DIR"
	cp "$ROOT"/out/images/emulator/*-ext4-combined-efi.img.gz "$IMAGE"
	cp "$KEY.pub" "$DIR/$TAG.pub"
	echo "$IMAGE"
	exit 0
fi

SRC="$DIR/$TAG.src"
rm -rf "$SRC"
mkdir -p "$SRC/out/emulator"
trap 'rm -rf "$SRC"' EXIT
git -C "$ROOT" archive "$TAG" | tar -x -C "$SRC"
[ ! -f "$ROOT/config/local.env" ] || cp "$ROOT/config/local.env" "$SRC/config/"
cp "$KEY" "$KEY.pub" "$SRC/out/emulator/"

echo "==> building the $TAG emulator image" >&2
"$SRC/scripts/emulator.sh" build >&2
mv "$SRC"/out/images/emulator/*-ext4-combined-efi.img.gz "$IMAGE"
cp "$KEY.pub" "$DIR/$TAG.pub"
echo "$IMAGE"
