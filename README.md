# x1c10-ubuntu

Setup scripts for a **ThinkPad X1 Carbon Gen 10** on **Ubuntu 26.04** (GNOME 50): disk
encryption, 5G modem, fingerprint and face login, sensors, and a few desktop fixes.

> **Made for one laptop.** The scripts change disk encryption, login and kernel modules. They
> check what they can and most have an `undo`, but read a script before you run it, and have a
> backup. No warranty. Not affiliated with Lenovo, Canonical, Fibocom, 1Password or Kakao.

> **AI-assisted:** written with [Claude Code](https://claude.com/claude-code).

## Get it
```bash
git clone --recurse-submodules https://github.com/maxswjeon/x1c10-ubuntu
```
In a clone without the submodule: `git submodule update --init`.

Run the scripts as your normal user, without `sudo`. Each one explains itself at the top, and
most print their options when started without any.

## What is here

### Disk (`disk/`)
| Script | What it does |
|---|---|
| `luks-optimize.sh` | Changes LUKS sectors from 512 to 4096 bytes on the running system, after a rehearsal on a disk image. Also turns on TRIM and the SSD speed settings. **Rewrites the whole disk: back up first.** |
| `tpm-unlock.sh` | Unlocks the disk at boot with the TPM, with or without a PIN |
| `disk-prompt.sh` | One question at boot that takes the TPM PIN or the disk passphrase. systemd's own takes only the PIN |
| `zswap.sh` | Compressed swap cache in RAM in front of a 16 GB swap file |
| `zram.sh` | The alternative: compressed swap in RAM only. `zswap.sh undo` uses it |

### 5G modem, Fibocom FM350-GL (`modem/`)
| Script | What it does |
|---|---|
| `unlock.sh` | Makes the FCC unlock reliable. ModemManager's own script uses the AT port, which ModemManager reads at the same time, so the answer can get lost and 5G stays off. This one asks over MBIM |
| `no-wake.sh` | Stops the modem from waking the sleeping laptop |
| `after-sleep.sh` | Brings the modem back when it restarted itself during sleep and ModemManager lost it |
| `gps.sh` | **Experiment, GPS not confirmed yet.** Adds the missing GNSS port to the `mtk_t7xx` driver, see [modem/gps](modem/gps/README.md) |

### Login (`login/`)
| Script | What it does |
|---|---|
| `fingerprint-window.sh` | Fingerprint in the system password window (polkit), which 1Password uses |
| `sudo.sh` | Fingerprint for `sudo`, or face and fingerprint at the same time |
| `ir-camera-driver.sh` | Installs the driver for the infrared camera from the `ir-camera` submodule |
| `ir-face.sh` | Face login for the lock screen and the password window |
| `gaze-ir.sh` | Lets [Gaze](https://github.com/GunduLabs/gaze) check the face instead, with the same infrared camera |
| `login-screen.sh` | Face or fingerprint at the login screen after a boot, and an open GNOME keyring after it |

Start with the fingerprint, then `ir-camera-driver.sh`, then `ir-face.sh setup`. `gaze-ir.sh` is
optional and comes last.

A face match alone never approves `sudo` or the password window: it also needs Enter, because a
camera sees you even when you didn't mean to approve anything. The face counts only for `sudo`
typed in a terminal window and for the window that GNOME Shell itself shows, so background
programs can't use it. Face matching here is a convenience, **not as strong as Windows Hello**; see
[Security](https://github.com/eunwoo1104/x1c11-ir-camera#security) in the driver project.

### Sensors, desktop, VM
| File | What it does |
|---|---|
| `sensors/sensor-check.sh` | Reads the accelerometers, hinge angle and vision chip, and tests GPS |
| `desktop/korean-input-and-wine.sh` | Korean input (ibus-hangul) and Wine |
| [`desktop/kakaotalk/`](desktop/kakaotalk/README.md) | KakaoTalk for Windows with Wine: Hangul input, colour emoji and the tray icon work |
| `desktop/trackpad-scroll-speed.sh` | Two-finger scroll speed, with [Wayland Scroll Factor](https://github.com/daniel-g-carrasco/wayland-scroll-factor) |
| `desktop/dash-to-panel-icon-padding.sh` | Icon padding in Dash to Panel |
| `desktop/taskbar-tray.sh` | Windows-like right end of the taskbar in Dash to Panel: tray icons behind an arrow, and a two-line clock |
| `vm/win11-memory.py` | Grows and shrinks a libvirt VM named `win11` with the memory Windows needs. `win11-memory.service` runs it as a user service |

## Gaze with the IR camera
Gaze opens only ready-made cameras, not a raw IPU6 sensor with a separate light. `login/gaze-ir/ir-bridge.py`
shows it the sensor as a virtual camera (`v4l2loopback`), as [Gaze's docs](https://gaze.gundulabs.com/main/guide/configuration.html)
describe for such sensors. The sensor and the light are on only while Gaze looks, only root can use
the virtual camera, and stored pictures are overwritten after every use.

On this Gen 10, 25 of 30 tests passed, in about 2 seconds. Four failures were a face too close to the
edge of the picture, one was sitting too still. **Not tested: whether it rejects a printed photo.**

## IR camera on the Gen 10
The driver in `ir-camera/` is [eunwoo1104/x1c11-ir-camera](https://github.com/eunwoo1104/x1c11-ir-camera),
made for the Gen 11, through
[a fork](https://github.com/maxswjeon/x1c11-ir-camera). It also works on this Gen 10: OV9234 sensor, camera module `6BF115T2`,
CSI-2 port 0, 30 fps. It needs driver source for each kernel; a kernel without it keeps
Ubuntu's own camera modules, so the normal camera works and the IR camera doesn't.

## License
MIT, see [LICENSE](LICENSE), except:
- `modem/gps/`: GPL-2.0-only, see [modem/gps](modem/gps/README.md)
- `desktop/kakaotalk/winex11-hangul-tray.patch`: LGPL-2.1-or-later, like Wine, see
  [COPYING.LIB](desktop/kakaotalk/COPYING.LIB)
- `ir-camera/`: a separate project with its own licenses
