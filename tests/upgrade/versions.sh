#!/usr/bin/env bash
# Copyright 2026 Supa Cudy contributors
# SPDX-License-Identifier: Apache-2.0
#
# Prints the releases to upgrade from, one tag per line: the previous one,
# the newest one minor version and three minor versions back, and the newest
# of the previous major version. While some of these do not exist yet, the
# newest other releases take their places.
#
#   tests/upgrade/versions.sh [VERSION] [TAG...]   (arguments are for its test)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CURRENT="${1:-$(sed -n 's/^PKG_VERSION:=//p' "$ROOT/packages/supacudy-base/Makefile")}"
[ $# = 0 ] || shift
TAGS="$*"
[ -n "$TAGS" ] || TAGS="$(git -C "$ROOT" tag -l 'v*')"

IFS=. read -r MAJOR MINOR _ <<< "$CURRENT"

# Releases older than the current version, newest first.
OLDER="$(
	{ printf '%s\n' "$TAGS" | tr ' ' '\n' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true; echo "v$CURRENT"; } |
		sort -Vru | awk -v current="v$CURRENT" 'found; $0 == current { found = 1 }'
)"

newest() {
	printf '%s\n' "$OLDER" | grep -E "^v$1\." | head -n 1 || true
}

CHOSEN=""
choose() {
	[ -n "$1" ] || return 1
	case " $CHOSEN " in *" $1 "*) ;; *) CHOSEN="$CHOSEN $1" ;; esac
}

MISSING=0
choose "$(printf '%s\n' "$OLDER" | head -n 1)" || true
for back in 1 3; do
	{ [ "$MINOR" -ge "$back" ] && choose "$(newest "$MAJOR\\.$((MINOR - back))")"; } || MISSING=$((MISSING + 1))
done
{ [ "$MAJOR" -ge 1 ] && choose "$(newest "$((MAJOR - 1))\\.[0-9]+")"; } || MISSING=$((MISSING + 1))

for tag in $OLDER; do
	[ "$MISSING" -gt 0 ] || break
	case " $CHOSEN " in *" $tag "*) continue ;; esac
	choose "$tag"
	MISSING=$((MISSING - 1))
done

for tag in $CHOSEN; do echo "$tag"; done
