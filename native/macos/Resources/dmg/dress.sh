#!/bin/bash
# Dresses an Amore-built DMG in our artwork: replaces its window background (same path, so the window layout's
# reference to it still resolves), gives the mounted disk the app's icon, then signs, notarizes and staples the result.
# Usage: dress.sh <in.dmg> <out.dmg> <codesign identity> <notarytool keychain profile>
set -euo pipefail
in="$1" out="$2" identity="$3" profile="$4"
art="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'hdiutil detach "$work/mnt" -quiet 2>/dev/null || true; rm -rf "$work"' EXIT

hdiutil convert "$in" -format UDRW -o "$work/rw.dmg" -quiet
hdiutil attach "$work/rw.dmg" -readwrite -nobrowse -noverify -noautoopen -mountpoint "$work/mnt" -quiet

cat "$art/background.png" > "$work/mnt/.background/background.png"  # in place: keeps the file the layout points at
cp "$art/../brand/AppIcon.icns" "$work/mnt/.VolumeIcon.icns"
# Finder flags: kHasCustomIcon (0x0400) on the volume root, so Finder uses .VolumeIcon.icns
xattr -wx com.apple.FinderInfo "0000000000000000040000000000000000000000000000000000000000000000" "$work/mnt"

sync
hdiutil detach "$work/mnt" -quiet
rm -f "$out"
hdiutil convert "$work/rw.dmg" -format ULMO -o "$out" -quiet
codesign --force --sign "$identity" --timestamp "$out"
xcrun notarytool submit "$out" --keychain-profile "$profile" --wait
xcrun stapler staple "$out"
