#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Builds RollinLlamaFlasher.exe: the web flasher in docs/ as a single Windows
# program (x64, no console window, tray icon).
#
# Needs Go 1.22+ and x86_64-w64-mingw32-windres (Debian/Ubuntu package
# binutils-mingw-w64-x86-64) for the icon and version resources.
#
#   windows/build.sh [output.exe]
set -e
cd "$(dirname "$0")"
OUT="${1:-RollinLlamaFlasher.exe}"

# Embed a fresh copy of the flasher page. build.json gets the commit SHA and
# build time filled in, the same way the GitHub Pages build does, so the
# footer shows which commit this EXE was built from.
rm -rf flasher
mkdir flasher
cp ../docs/*.html ../docs/*.js ../docs/*.svg flasher/
REV="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}"
printf '{"rev": "%s", "built": "%s"}\n' "$REV" "$(date -u '+%Y-%m-%d %H:%M UTC')" > flasher/build.json

x86_64-w64-mingw32-windres --preprocessor=cat -c 65001 -O coff res.rc -o rsrc_windows_amd64.syso

GOOS=windows GOARCH=amd64 CGO_ENABLED=0 \
  go build -trimpath -ldflags="-s -w -H windowsgui" -o "$OUT" .
echo "Built windows/$OUT"
