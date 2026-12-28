# KakaoTalk on Ubuntu with Wine

The new Qt6 version of KakaoTalk for Windows, with working Hangul input, colour emoji and tray icon.
Made for Ubuntu 26.04 (GNOME on Wayland) with a 2x display.

```bash
sudo apt install wine wine64 ibus-hangul fonts-noto-cjk
bash install.sh
```

`install.sh` only does what is missing or out of date, so it is safe to run again. It keeps chats
and the login. Quit KakaoTalk from its tray icon and open it again afterwards.

**After a Wine update, run `install.sh` again.** The X11 driver only fits the Wine version it was
built for. Until then KakaoTalk uses Wine's own driver: no letters get lost, but the syllable you
are typing is not shown in the text box, and the tray icon is cut off.

## Files

| File | What it is |
|---|---|
| `install.sh` | Sets up everything below |
| `kakaotalk` | The launcher, installed to `~/.local/bin` |
| `settings.reg` | Wine settings: Korean, 2x size, fonts, driver |
| `build-driver.sh` | Builds Wine's X11 driver with the patch, for the installed Wine |
| `winex11-hangul-tray.patch` | The changes to that driver, made for Wine 10.0 |
| `build-emoji-font.sh`, `emoji-outline.py` | Build the colour emoji font from Twemoji Mozilla 0.7.0 |

## Where it is installed

| Place | Content |
|---|---|
| `~/.local/share/wineprefixes/kakaotalk` | KakaoTalk's own Wine folder, **with chats and login** |
| `~/.local/lib/kakaotalk-wine` | The built driver. Only KakaoTalk uses it |
| `~/.local/bin/kakaotalk` | The launcher |
| `~/.local/share/applications/wine/Programs/KakaoTalk.desktop` | The app menu entry |

## What it works around

- **Hangul.** Wine reports the input method as closed after every syllable, which resets ibus:
  "생일이네" became "ㅇㄹ네". Wine 11.0 and 12.0-rc3 break syllables too. The patch removes that
  report and delivers finished syllables in the right order.
- **Tray icon.** GNOME gives it 16x16 pixels, but Wine draws 32x32 on a 2x display and only the
  middle was visible. The patch scales it.
- **Colour emoji.** Wine cannot draw bitmap emoji such as Noto Color Emoji, and Qt draws nothing for
  the original Twemoji Mozilla because its plain outlines are empty. The script fills them. The font
  has the emoji of Unicode 14, newer ones are missing.
- **Invisible typing.** With Direct3D the window does not redraw, so the launcher selects OpenGL.

## Undo

- Only the driver: delete `~/.local/lib/kakaotalk-wine`.
- Everything, **including chats that are only on this computer**: delete the four places above.

## License
`winex11-hangul-tray.patch` changes Wine's code, so it has Wine's license: LGPL-2.1-or-later, see
[COPYING.LIB](COPYING.LIB). The rest is MIT like this repository. The patch was written with an AI,
and Wine does not accept AI-written code, so please don't send it to Wine.

KakaoTalk, the Wine source and the emoji font are not in this folder. The scripts download them from
Kakao, WineHQ and Mozilla.
