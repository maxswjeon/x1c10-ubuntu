#!/usr/bin/env bash
# Build the colour emoji font for KakaoTalk from Twemoji Mozilla 0.7.0. No sudo needed.
#
#   bash build-emoji-font.sh OUTPUT.ttf
#
# install.sh runs this when the font is missing. See emoji-outline.py for what it changes.
set -euo pipefail

[ $# -eq 1 ] || { sed -n '2,6s/^# \{0,1\}//p' "$0"; exit 1; }
here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
out="$(realpath -m "$1")"
mkdir -p "$HOME/.cache"
work="$(mktemp -d "$HOME/.cache/kakaotalk-font.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
cd "$work"

curl -fsSL -o in.ttf https://github.com/mozilla/twemoji-colr/releases/download/v0.7.0/Twemoji.Mozilla.ttf
echo "6d90152ee0d29e82fe2a87793af5aa4b7ad13e6538360889e141e81ed299ee8e  in.ttf" | sha256sum -c --quiet
apt-get download python3-fonttools >/dev/null
dpkg -x python3-fonttools_*.deb root
python3 -I "$here/emoji-outline.py" "$work/root/usr/lib/python3/dist-packages" in.ttf out.ttf
mkdir -p "$(dirname "$out")"
cp out.ttf "$out.new"
mv -f "$out.new" "$out"
echo "Saved $out"
