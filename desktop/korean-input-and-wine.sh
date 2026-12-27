#!/usr/bin/env bash
# Install Korean input (ibus-hangul) and Wine (for KakaoTalk).
# Run as your normal user:  bash korean-input-and-wine.sh
# Log out and back in afterwards.
set -euo pipefail

[ "$(id -u)" -ne 0 ] || { echo "Run this without sudo. It asks for your password itself."; exit 1; }

sudo apt update
sudo apt install ibus-hangul wine wine64

# Replaces the plain Korean keyboard layout, which cannot type Hangul.
gsettings set org.gnome.desktop.input-sources sources "[('ibus', 'hangul')]"
gsettings get org.gnome.desktop.input-sources sources

echo
echo "Done. Log out and back in."
