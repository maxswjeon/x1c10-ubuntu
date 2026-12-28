#!/usr/bin/env bash
# Install KakaoTalk (the new Qt6 version for Windows) with Wine, or repair an existing install.
#
#   bash install.sh          do whatever is missing or out of date
#   bash install.sh driver   build the X11 driver again even if it is up to date
#
# Run it again after a Wine update: until then typing is less comfortable and the tray icon is
# cut off. Chats and the login stay as they are. Quit and reopen KakaoTalk afterwards.
# No sudo needed. Wine and ibus-hangul must be installed: sudo apt install wine wine64 ibus-hangul
set -euo pipefail

die() { echo "STOP: $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || die "run this without sudo."
case "${1:-}" in '' | driver) ;; *) sed -n '2,9s/^# \{0,1\}//p' "$0"; exit 1 ;; esac
command -v wine >/dev/null || die "Wine is missing: sudo apt install wine wine64"
[ -n "$(fc-list 'Noto Sans CJK KR')" ] || die "the Korean font is missing: sudo apt install fonts-noto-cjk"

here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
export WINEPREFIX="$HOME/.local/share/wineprefixes/kakaotalk" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
driver="$HOME/.local/lib/kakaotalk-wine"
windows="$WINEPREFIX/drive_c/windows"
app="$WINEPREFIX/drive_c/users/$USER/AppData/Local/Programs/Kakao/KakaoTalk"
mkdir -p "$HOME/.cache" "$HOME/.local/bin" "$(dirname "$WINEPREFIX")"
work="$(mktemp -d "$HOME/.cache/kakaotalk-install.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

if [ ! -e "$WINEPREFIX/system.reg" ]; then
    echo "== Creating the Wine folder"
    wineboot -i 2>/dev/null
fi

echo "== X11 driver"
if [ "${1:-}" != driver ] && [ -s "$driver/libwine-version" ] &&
   [ "$(cat "$driver/libwine-version")" = "$(dpkg-query -W -f='${Version}' libwine)" ]; then
    echo "Up to date."
elif ! bash "$here/build-driver.sh" "$driver"; then
    echo "The driver could not be built. KakaoTalk works without it, using Wine's own driver."
fi
if [ -e "$driver/x86_64-windows/winex11hangul.drv" ]; then
    cp "$driver/x86_64-windows/winex11hangul.drv" "$windows/system32/winex11hangul.drv.new"
    mv -f "$windows/system32/winex11hangul.drv.new" "$windows/system32/winex11hangul.drv"
fi

echo "== Emoji font"
if [ -e "$windows/Fonts/Twemoji.Mozilla.ttf" ]; then echo "Already there."
else bash "$here/build-emoji-font.sh" "$windows/Fonts/Twemoji.Mozilla.ttf"; fi

echo "== Wine settings"
{ printf '\xff\xfe'; sed 's/$/\r/' "$here/settings.reg" | iconv -f UTF-8 -t UTF-16LE; } >"$work/settings.reg"
wine regedit /S "Z:${work//\//\\}\\settings.reg" 2>/dev/null
loaded="$(wine reg query 'HKCU\Software\Wine\Drivers' /v Graphics 2>/dev/null || true)"
[[ "$loaded" == *x11hangul* ]] || die "Wine did not take the settings."
echo "Loaded."

echo "== KakaoTalk"
if [ -e "$app/bin/KakaoTalkUI.exe" ]; then echo "Already installed."
else
    curl -fL --progress-bar -o "$work/KakaoTalk_Setup.exe" https://lk.kakaocdn.net/talkpc/talk/qwin64/KakaoTalk_Setup.exe
    echo "If the installer warns about running as administrator, click OK. Wine always looks like that."
    wine "Z:${work//\//\\}\\KakaoTalk_Setup.exe" /S 2>/dev/null || true
    [ -e "$app/bin/KakaoTalkUI.exe" ] || die "KakaoTalk's installer did not finish."
fi

echo "== Launcher and app menu"
install -m 755 "$here/kakaotalk" "$HOME/.local/bin/kakaotalk"
menu="$HOME/.local/share/applications/wine/Programs/KakaoTalk.desktop"
# Wine saves the icon when it creates the menu entry. The full path makes GNOME find it.
icon="$(find "$HOME/.local/share/icons/hicolor/256x256/apps" -name '*_KakaoTalkUI.0.png' 2>/dev/null | head -1 || true)"
mkdir -p "$(dirname "$menu")"
cat >"$menu" <<EOF
[Desktop Entry]
Name=KakaoTalk
Exec=$HOME/.local/bin/kakaotalk
Type=Application
StartupNotify=true
Path=$WINEPREFIX/dosdevices/c:/users/$USER/AppData/Local/Programs/Kakao/KakaoTalk
Icon=${icon:-wine}
StartupWMClass=kakaotalkui.exe
EOF
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true

echo
echo "Done. If KakaoTalk is open, quit it from its tray icon and open it again."
