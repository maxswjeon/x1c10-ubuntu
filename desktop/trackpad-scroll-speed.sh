#!/usr/bin/env bash
# Sets the two-finger scroll speed of the trackpad. GNOME has no setting for it,
# so this installs Wayland Scroll Factor (WSF), which scales scrolling inside
# gnome-shell. The mouse wheel and the pointer speed stay as they are.
# https://github.com/daniel-g-carrasco/wayland-scroll-factor
#
#   bash trackpad-scroll-speed.sh         install, at 0.5 (half speed)
#   bash trackpad-scroll-speed.sh 0.3     same, at another speed; smaller is slower
#   bash trackpad-scroll-speed.sh undo    remove it
#
# Log out and back in after installing or removing. Once it is running, change
# the speed at any time with "wsf set 0.3"; that needs no new login.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "Run this without sudo. It asks for your password itself."; exit 1; }

value="${1:-0.5}"
if [[ "$value" != undo && ! "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "Usage: $0 [speed|undo]" >&2
  exit 1
fi

if [ "$value" = undo ]; then
  wsf disable
  sudo apt remove wayland-scroll-factor
  echo
  echo "Removed. Log out and back in to finish."
  exit 0
fi

if ! command -v wsf >/dev/null; then
  # Pinned to the package whose contents were looked at on 2026-12-27.
  version="1.0.7"
  sha256="7d567ee4416b3083e710a6684ff64165e1c9539a6310550cea19a58e42d2b5ac"
  name="wayland-scroll-factor_${version}-1_amd64.deb"

  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' EXIT
  chmod 755 "$dir"  # lets apt's own user read the file

  echo "== Download =="
  curl -fL -o "$dir/$name" \
    "https://github.com/daniel-g-carrasco/wayland-scroll-factor/releases/download/v$version/$name"
  echo "$sha256  $dir/$name" | sha256sum -c -

  echo "== Install =="
  sudo apt install --no-install-recommends "$dir/$name"
fi

echo "== Scroll speed: $value =="
wsf set "$value"
wsf enable

echo
echo "Done. Log out and back in, then fine-tune with, for example:  wsf set 0.4"
