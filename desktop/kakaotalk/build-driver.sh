#!/usr/bin/env bash
# Build Wine's X11 driver with winex11-hangul-tray.patch, for the installed Wine. No sudo needed.
#
#   bash build-driver.sh [OUTPUT_DIR]     default: ~/.local/lib/kakaotalk-wine
#   KEEP=1 bash build-driver.sh ...       keep the build folder in ~/.cache
#
# install.sh runs this when Wine has changed. The compiler tools and headers are downloaded with
# apt-get and unpacked in the build folder, nothing is installed. Needs gcc, make and perl.
set -euo pipefail

die() { echo "STOP: $*" >&2; exit 1; }
here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
out="$(realpath -m "${1:-$HOME/.local/lib/kakaotalk-wine}")"
multiarch=x86_64-linux-gnu
stock=/usr/lib/$multiarch/wine

[ "$(dpkg --print-architecture)" = amd64 ] || die "this only works on amd64."
for tool in gcc make perl curl; do command -v $tool >/dev/null || die "$tool is missing."; done
version="$(dpkg-query -W -f='${Version}' libwine 2>/dev/null)" || die "Wine is not installed."
upstream="${version%%[~+-]*}"                                     # 10.0~repack-12ubuntu1 -> 10.0
case $upstream in *.0) folder=$upstream ;; *) folder="${upstream%%.*}.x" ;; esac

mkdir -p "$HOME/.cache"
work="$(mktemp -d "$HOME/.cache/kakaotalk-driver.XXXXXX")"
[ -n "${KEEP:-}" ] && echo "Build folder: $work" || trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work"/{debs,root,cache/wine,build}

echo "1/4 Downloading the source of Wine $upstream and the build tools"
curl -fsSL -o "$work/wine.tar.xz" "https://dl.winehq.org/wine/source/$folder/wine-$upstream.tar.xz" &
source_pid=$!
(cd "$work/debs" && apt-get download flex bison m4 libfl2 libx11-dev libxext-dev x11proto-dev \
    libxrender-dev libxfixes-dev libxcursor-dev libxi-dev libxrandr-dev libxinerama-dev \
    libxcomposite-dev libxxf86vm-dev libxau-dev libxdmcp-dev libxcb1-dev libgl-dev libglx-dev \
    libegl-dev libfreetype-dev libpng-dev zlib1g-dev libvulkan-dev khronos-api \
    libxml-libxml-perl libxml-namespacesupport-perl libxml-sax-perl libxml-sax-base-perl) >/dev/null
wait $source_pid || die "could not download the source of Wine $upstream."
[ "$upstream" != 10.0 ] ||
    echo "c5e0b3f5f7efafb30e9cd4d9c624b85c583171d33549d933cd3402f341ac3601  $work/wine.tar.xz" | sha256sum -c --quiet
for deb in "$work"/debs/*.deb; do dpkg -x "$deb" "$work/root"; done
tar -C "$work" -xf "$work/wine.tar.xz"
src="$work/wine-$upstream"

# The -dev packages link to libraries that are installed on the system, not unpacked here.
lib="$work/root/usr/lib/$multiarch"
for link in $(find "$lib" -maxdepth 1 -xtype l); do
    ln -sfn "/usr/lib/$multiarch/$(basename "$(readlink "$link")")" "$link"
done

echo "2/4 Applying the patch"
patch -d "$src" -p1 --forward <"$here/winex11-hangul-tray.patch" >"$work/patch.log" ||
    { cat "$work/patch.log"; die "the patch does not fit Wine $upstream and has to be updated."; }

# Ubuntu generates this table of OpenGL functions from its own khronos-api package. Wine crashes
# in OpenGL if the driver was built with a different table. The generator counts the version up.
header="$src/include/wine/wgl_driver.h"
define="$(grep '^#define WINE_WGL_DRIVER_VERSION' "$header")"
commit="$(sed -n 's/^my \$commit="\([0-9a-f]*\)";$/\1/p' "$src/dlls/opengl32/make_opengl")"
[ -n "$commit" ] || die "make_opengl has changed, this script has to be updated."
cp "$work/root/usr/share/khronos-api/gl.xml" "$work/cache/wine/gl-$commit.xml"
cp "$work/root/usr/share/khronos-api/wgl.xml" "$work/cache/wine/wgl-$commit.xml"
perl_abi="$(echo "$lib"/perl5/5.*)"
(cd "$src/dlls/opengl32" && XDG_CACHE_HOME="$work/cache" \
    PERL5LIB="$perl_abi:$work/root/usr/share/perl5" perl ./make_opengl)
sed -i "s/^#define WINE_WGL_DRIVER_VERSION.*/$define/" "$header"

echo "3/4 Building, this takes about a minute"
export PATH="$work/root/usr/bin:$PATH" LD_LIBRARY_PATH="$lib" PKG_CONFIG=false
export BISON_PKGDATADIR="$work/root/usr/share/bison" M4="$work/root/usr/bin/m4"
include="$work/root/usr/include"
export CPPFLAGS="-I$include -I$include/$multiarch -I$include/freetype2" LDFLAGS="-L$lib" X_CFLAGS="-I$include"
export CFLAGS="-g -O2 -ffile-prefix-map=$work=."                # keep the build path out of the driver
cd "$work/build"
without=()
for x in gstreamer alsa pulse cups sane gphoto krb5 gnutls sdl wayland dbus capi ffmpeg opencl pcap \
    pcsclite udev unwind usb v4l2 inotify netapi oss gettext fontconfig; do without+=("--without-$x"); done
"$src/configure" --enable-win64 --without-mingw --disable-tests "${without[@]}" \
    --x-includes="$include" --x-libraries="$lib" >configure.log 2>&1 || { tail -20 configure.log; die "configure failed."; }
nice make -j"$(nproc)" dlls/winex11.drv/winex11.so >make.log 2>&1 || { tail -20 make.log; die "the build failed."; }
unset LD_LIBRARY_PATH

echo "4/4 Installing to $out"
mkdir -p "$out/x86_64-unix" "$out/x86_64-windows"
# Move into place: KakaoTalk may be using the old file.
strip -o "$out/x86_64-unix/winex11hangul.so.new" dlls/winex11.drv/winex11.so
mv -f "$out/x86_64-unix/winex11hangul.so.new" "$out/x86_64-unix/winex11hangul.so"
cp "$stock/x86_64-windows/winex11.drv" "$out/x86_64-windows/winex11hangul.drv.new"
mv -f "$out/x86_64-windows/winex11hangul.drv.new" "$out/x86_64-windows/winex11hangul.drv"
echo "$version" >"$out/libwine-version"
echo "Built for libwine $version."
