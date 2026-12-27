# GNSS port for the FM350-GL

License: GPL-2.0-only, see [COPYING](COPYING).

- `src/7.0.0-56/`: `drivers/net/wwan/t7xx/` from Ubuntu's kernel, tag `Ubuntu-7.0.0-56.56`, unmodified.
- `gnss-port.patch`: adds the GNSS port as `/dev/gnss0`. The channel numbers and queue come from
  ["net: wwan: t7xx: Add AP CLDMA and GNSS port"](https://lists.openwall.net/netdev/2022/06/14/257)
  (Haijun Liu, Moises Veleta, 2022). Only the CLDMA part of it is in Linux.

Status: builds and matches the kernel's interface. Not confirmed yet that GPS works with it.

## Another kernel
Each kernel version needs its own source. For `7.0.0-60-generic`, copy
`drivers/net/wwan/t7xx/` from the package `linux-source-7.0.0` of that version, or from the tag
in [Ubuntu's kernel repository](https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute),
to `src/7.0.0-60/`. Then run `bash ../gps.sh build`, which changes nothing on the system.
