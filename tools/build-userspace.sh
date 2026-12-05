#!/bin/bash
# Cross-build the aarch64 userspace helpers that Debian does not package:
#   - pd-mapper, rmtfs, tqftpserv  (Qualcomm radio service chain)
#   - hexagonrpcd                  (serves the sensor registry to the SLPI)
#   - libssc + iio-sensor-proxy with SSC support (sensor data via SLPI)
#
# Intended to run on ubuntu-24.04 in GitHub Actions.  Produces a tarball
# rooted at ./out/ with:
#   sbin/     pd-mapper, rmtfs, tqftpserv, hexagonrpcd
#   lib/      libssc.so*, and iio-sensor-proxy's libssc drivers
#   bin/      iio-sensor-proxy
#   units/    systemd units + udev rules
set -euxo pipefail

CROSS=${CROSS:-aarch64-linux-gnu-}
WORK=${WORK:-/tmp/hotdogb-userspace}
OUT=${OUT:-out}
# Where the arm64 packages come from.  TUNA mirrors the ports tree more
# completely than the official archive, but it is only reachable from
# mainland China: a GitHub runner sits in AWS and cannot connect to it at
# all, which silently leaves the arm64 index empty.  Default to the official
# archive and let local builds override it.
#   PORTS_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/ubuntu-ports
PORTS_MIRROR=${PORTS_MIRROR:-http://ports.ubuntu.com/ubuntu-ports}
# Resolve every path before the first cd/mkdir: the script later does
# `cd "$WORK"`, and a relative $OUT or $0 would then point inside the build
# tree instead of the staging tree / the checkout.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=${REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}
case $WORK in /*) ;; *) WORK=$PWD/$WORK ;; esac
case $OUT in /*) ;; *) OUT=$PWD/$OUT ;; esac
rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"/{sbin,lib,bin,units,include}

PKGS=(
  build-essential gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu
  libc6-dev-arm64-cross liblzma-dev:arm64
  # iio-sensor-proxy needs libudev itself in addition to libgudev, plus the
  # systemd and polkit .pc files (dependency('systemd'), dependency(
  # 'polkit-gobject-1')), all of which are hard requirements in its meson.build.
  # libglib2.0-dev:arm64 is absent on purpose: it is installed further down
  # with dpkg because apt cannot resolve its Multi-Arch: foreign dependency.
  libgudev-1.0-dev:arm64 libudev-dev:arm64
  libsystemd-dev:arm64 libpolkit-gobject-1-dev:arm64
  # qmi-glib.pc Requires: mbim-glib, so libqmi is not enough on its own.
  libqmi-glib-dev:arm64 libmbim-glib-dev:arm64
  libprotobuf-c-dev:arm64
  # protoc-c is a native tool but libssc regenerates its protobuf sources.
  # protobuf-c-compiler is installed separately with dpkg below: its noble
  # package depends on the pre-t64 libprotobuf32/libprotoc32 names, which
  # makes apt reject the whole install transaction.
  protobuf-compiler
  meson ninja-build pkg-config
  libqmi-utils curl git patch xz-utils
)
# rmtfs and tqftpserv come from the Debian packages already installed by
# build_debian_rootfs.sh; only pd-mapper is missing there (no Debian package).
# Building it statically needs libqrtr.a but not libudev, avoiding the
# unavailable static libudev on Ubuntu.
if [ "${INSTALL_DEPS:-1}" = 1 ]; then
  # Ubuntu's native archive (archive/security.ubuntu.com) has no binary-arm64
  # index: enabling arm64 makes `apt update` 404.  Pin every existing source
  # to amd64, then add ports.ubuntu.com for the arm64 dev packages.
  PORTS_SUITE=${PORTS_SUITE:-$(. /etc/os-release 2>/dev/null && echo "$VERSION_CODENAME")}
  [ -n "$PORTS_SUITE" ] || PORTS_SUITE=noble
  sudo mkdir -p /etc/apt/sources.list.d
  # deb822 .sources files -> insert Architectures after the Types line.
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    if ! grep -q '^Architectures:' "$f"; then
      sudo sed -i '/^Types:/a Architectures: amd64' "$f"
    fi
  done
  # Legacy one-line sources in /etc/apt/sources.list, if any.
  if [ -s /etc/apt/sources.list ]; then
    # Idempotent: drop any existing [arch=...] before adding ours, otherwise a
    # re-run yields "deb [arch=amd64] [arch=amd64] http://..." and apt dies
    # with "Malformed entry ... (URI parse)".
    sudo sed -i -E 's/^deb (\[[^]]*\] )?/deb [arch=amd64] /' /etc/apt/sources.list
  fi
  cat <<EOF | sudo tee /etc/apt/sources.list.d/arm64-ports.list
deb [arch=arm64] $PORTS_MIRROR $PORTS_SUITE main universe
deb [arch=arm64] $PORTS_MIRROR $PORTS_SUITE-updates main universe
deb [arch=arm64] $PORTS_MIRROR $PORTS_SUITE-security main universe
EOF
  sudo dpkg --add-architecture arm64
  sudo apt-get update
  # apt-get update exits 0 even when a source times out or 404s -- it only
  # writes a W: line -- so the exit status proves nothing.  The only reliable
  # signal is whether the arm64 index actually landed; without it every
  # package comes back as "has no installation candidate" much later.
  if ! apt-cache show libc6:arm64 >/dev/null 2>&1; then
    echo "no arm64 index from $PORTS_MIRROR, retrying with ports.ubuntu.com"
    sudo sed -i "s|$PORTS_MIRROR|http://ports.ubuntu.com/ubuntu-ports|" \
      /etc/apt/sources.list.d/arm64-ports.list
    sudo apt-get update
    apt-cache show libc6:arm64 >/dev/null 2>&1 || {
      echo "ERROR: no arm64 package index after retry, giving up" >&2
      exit 1
    }
  fi
  # protobuf-c-compiler in noble depends on libprotobuf32/libprotoc32, the
  # pre-t64 package names; the t64 transition renamed them to
  # libprotobuf32t64/libprotoc32t64 with the same SONAMEs.  apt cannot build
  # a plan containing it and rejects the ENTIRE command with "Unmet
  # dependencies ... not going to be installed", which is what kept taking
  # every other package down with it.  Install the runtime libraries
  # normally and unpack the compiler with dpkg instead; the SONAMEs it links
  # against are present.
  sudo apt-get install -y --no-install-recommends \
    libprotobuf32t64 libprotoc32t64
  (
    cd /tmp
    rm -f ./protobuf-c-compiler*.deb
    apt-get download protobuf-c-compiler
    sudo dpkg -i --force-depends ./protobuf-c-compiler*.deb
    rm -f ./protobuf-c-compiler*.deb
  )
  # protoc-c must actually run for libssc's protobuf regeneration.
  protoc-c --version

  # The arm64 development chain is installed with dpkg for the same reason:
  # apt's resolver refuses to build it here (libglib2.0-dev-bin:arm64 is
  # Multi-Arch: foreign and its exact-version dependency on the -dev package
  # ends in "held broken packages"), while every version involved is in fact
  # published for arm64.  dpkg does no cross-architecture resolution, so
  # pull the packages straight from the archive and unpack them.
  sudo apt-get install -y --no-install-recommends \
    libc6:arm64 libffi8:arm64 libpcre2-8-0:arm64 zlib1g:arm64 \
    libmount1:arm64 libblkid1:arm64 libselinux1:arm64

  # Build a dependency-only placeholder.  dpkg has no cross-architecture
  # resolution, so an arm64 -dev package whose Depends: pulls in an arm64
  # python3 / pkgconf that cannot exist on an amd64 host leaves the dpkg
  # database half-configured -- and apt then refuses *every* later install
  # with "unmet dependencies", including git and patch.  A stub with no files
  # satisfies the graph without shadowing the host's own tools.
  mkstub() {
    _n=$1; _v=$2; _ma=${3:-}; _pv=${4:-}
    _d=/tmp/stub-$_n
    rm -rf "$_d"; mkdir -p "$_d/DEBIAN"
    {
      echo "Package: $_n"
      echo "Version: $_v"
      echo "Architecture: arm64"
      if [ -n "$_ma" ]; then echo "Multi-Arch: $_ma"; fi
      if [ -n "$_pv" ]; then echo "Provides: $_pv"; fi
      echo "Maintainer: ci <ci@invalid>"
      echo "Section: misc"
      echo "Priority: optional"
      echo "Description: dependency stub for the arm64 cross build"
      echo " Carries no files; it only keeps dpkg's dependency graph consistent."
    } > "$_d/DEBIAN/control"
    sudo dpkg-deb -b "$_d" "/tmp/stub-$_n.deb" >/dev/null
    sudo dpkg -i --force-depends "/tmp/stub-$_n.deb" >/dev/null
    # dpkg-deb ran as root, so the artefact belongs to root: /tmp is sticky,
    # an unprivileged rm cannot unlink it.
    sudo rm -rf "$_d" "/tmp/stub-$_n.deb"
  }

  # The real libglib2.0-dev-bin is Multi-Arch: foreign, so installing its
  # arm64 copy would replace /usr/bin/glib-compile-schemas on the host with an
  # arm64 binary and break meson.  It is needed only as a version constraint,
  # hence the stub.
  sudo dpkg --remove --force-depends libglib2.0-dev-bin:arm64 >/dev/null 2>&1 || true

  # Every arm64 -dev package pulls in libc6-dev:arm64, and installing that for
  # real would drop a second set of glibc headers over /usr/include and fight
  # the host's own libc6-dev.  The cross toolchain already ships libc for
  # aarch64 (libc6-dev-arm64-cross), so the dependency only has to look
  # satisfied.
  mkstub libc6-dev "$(dpkg-query -W -f='${Version}' libc6:arm64)" "" "libc-dev"

  (
    cd /tmp
    rm -f ./*glib2.0*.deb ./*-dev_*arm64.deb ./*girepository*.deb
    apt-get download \
      libglib2.0-0t64:arm64 libglib2.0-dev:arm64 \
      libffi-dev:arm64 libmount-dev:arm64 libblkid-dev:arm64 libpcre2-dev:arm64 \
      libselinux1-dev:arm64 zlib1g-dev:arm64 libgirepository-2.0-0:arm64
    sudo dpkg -i --force-depends --force-overwrite ./*.deb
    GLIB_VER=$(dpkg-deb -f ./libglib2.0-dev_*_arm64.deb Version)
    echo "glib arm64 version: $GLIB_VER"
    rm -f ./*.deb
    mkstub libglib2.0-dev-bin "$GLIB_VER" foreign
    mkstub pkgconf 1.8.1-2ubuntu0.1 ""
    mkstub python3 3.12.3-0ubuntu2 ""
    # libglib2.0-dev was unpacked before its stubbed dependencies existed, so
    # it is still marked half-configured; this turns it into a clean install
    # and keeps apt's resolver happy for the bulk install below.
    sudo dpkg --configure -a >/dev/null 2>&1 || true
  )
  if ! sudo apt-get install -y --no-install-recommends --allow-downgrades \
         "${PKGS[@]}"; then
    # One unsatisfiable entry makes apt reject the whole transaction, so fall
    # back to per-package installs and let the pkg-config check below be the
    # judge of what is actually missing.
    echo "bulk install failed, retrying package by package"
    echo "=== dpkg state of the cross chain ==="
    dpkg -l 2>/dev/null |
      grep -E "libglib2.0|libc6-dev|zlib1g-dev|pkgconf|^ii +python3 " |
      awk '{print $1, $2, $3}' || true
    echo "=== apt check ==="
    sudo apt-get check 2>&1 | tail -20 || true
    for p in "${PKGS[@]}"; do
      sudo apt-get install -y --no-install-recommends --allow-downgrades "$p" ||
        echo "WARNING: could not install $p"
    done
  fi
  # The cross build needs every one of these .pc files; fail loudly here
  # instead of with a confusing meson error later.
  for pc in glib-2.0 gudev-1.0 libudev libsystemd polkit-gobject-1 \
            libqmi-glib libmbim-glib libprotobuf-c; do
    [ -f "/usr/lib/aarch64-linux-gnu/pkgconfig/$pc.pc" ] || {
      echo "missing arm64 $pc.pc after the package install"; exit 1; }
  done

  # iio-sensor-proxy's meson asks for dependency('udev').  That .pc file is
  # shipped by the udev package in the arch-independent /usr/share/pkgconfig,
  # where libdir points at the *native* (x86_64) lib directory.  libudev-dev:
  # arm64 has the correct layout, so expose it under the name meson looks for
  # (the search path below keeps this copy ahead of /usr/share/pkgconfig).
  sudo cp /usr/lib/aarch64-linux-gnu/pkgconfig/libudev.pc \
          /usr/lib/aarch64-linux-gnu/pkgconfig/udev.pc
  # meson.build also reads udev_dep.get_pkgconfig_variable('udevdir') to place
  # the rules; that variable only exists in udev.pc, so restore it.
  echo 'udevdir=/lib/udev' | \
    sudo tee -a /usr/lib/aarch64-linux-gnu/pkgconfig/udev.pc >/dev/null
fi

cd "$WORK"
# Every dependency is fetched from the network and both hosts used here
# (github, codeberg, gitlab.freedesktop.org) occasionally answer 5xx or time
# out, which used to abort the whole job after hexagonrpcd and pd-mapper had
# already been built.  Retry with a growing backoff instead.
retry() { # $1=attempts, rest=command
  local n=$1 i=1
  shift
  until "$@"; do
    if [ "$i" -ge "$n" ]; then
      echo "giving up after $n attempts: $*" >&2
      return 1
    fi
    echo "retrying ($i/$n) in $((i * 5))s: $*" >&2
    sleep $((i * 5))
    i=$((i + 1))
  done
}
gitclone() { retry 4 git clone --depth 1 "$1" "$2"; }

# Meson cross file used by qrtr, tqftpserv, libssc and iio-sensor-proxy.
cat > aarch64.ini <<EOF
[binaries]
c = '${CROSS}gcc'
ar = '${CROSS}ar'
strip = '${CROSS}strip'
pkgconfig = 'pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF
# No [properties] sys_root here: the arm64 -dev packages are installed
# multiarch-style under the real /usr/include and /usr/lib/aarch64-linux-gnu,
# so the paths from pkg-config are already correct.  Setting sys_root would
# make meson prepend it again and gcc would miss glib.h.

# --- qrtr (provides libqrtr.a, needed by all three radio tools) ------------
gitclone https://github.com/linux-msm/qrtr.git qrtr
meson setup qrtr-build qrtr --cross-file aarch64.ini \
  -Ddefault_library=static
meson compile -C qrtr-build
# Find the static lib wherever meson placed it.
QRTR_LIB=$(find "$WORK/qrtr-build" -name 'libqrtr.a' | head -1)
[ -n "$QRTR_LIB" ] || { echo "libqrtr.a not built" >&2; exit 1; }
# Absolute path: make -C <subdir> changes cwd, so a relative -L breaks.
QRTR_A_DIR=$(cd "$(dirname "$QRTR_LIB")" && pwd)
QRTR_INC="$WORK/qrtr/include"

build_static() { # $1=dir  $2=binary  $3=extra CFLAGS  $4=extra LDLIBS
  local d=$1 bin=$2 cflags=$3 ldlibs=$4
  make -C "$d" clean >/dev/null 2>&1 || true
  make -C "$d" CC="${CROSS}gcc" AR="${CROSS}ar" \
    CFLAGS="-O2 -I$QRTR_INC $cflags" \
    LDFLAGS="-static -L$QRTR_A_DIR $ldlibs" "$bin"
  file "$d/$bin" | grep -q 'aarch64'
  install -m 0755 "$d/$bin" "$OUT/sbin/$bin"
}

# pd-mapper needs libqrtr + liblzma; its .qmi is pre-generated in-tree.
# rmtfs/tqftpserv are intentionally NOT built here: Debian ships both, and
# hotdogb-radio.sh prefers those services (rmtfs with the correct -r -P -s).
gitclone https://github.com/linux-msm/pd-mapper.git pd-mapper
build_static pd-mapper pd-mapper "" "-lqrtr -llzma"

# qrtr-lookup lets hotdogb-radio.sh `wifi` wait for the WLFW service before
# probing ath10k.  Without that gate the probe takes an SMMU fault and drops
# the SoC into EDL (verified 2026-11-27).
#
# qrtr has no Makefile any more: the tools are meson targets built from
# src/lookup.c against libqrtr.  Compile it with the cross gcc directly rather
# than through meson, because a meson-built executable links the *host* glibc
# (2.39 on the runner) while the rootfs ships an older one - it would fail at
# exec with "GLIBC_2.38 not found".  -static keeps it self-contained.
"${CROSS}gcc" -static -O2 -I"$QRTR_INC" \
  -o "$OUT/sbin/qrtr-lookup" "$WORK/qrtr/src/lookup.c" \
  -L"$QRTR_A_DIR" -lqrtr || {
  echo "qrtr-lookup build failed" >&2
  exit 1
}
file "$OUT/sbin/qrtr-lookup" | grep -q 'aarch64' || {
  echo "qrtr-lookup is not an aarch64 binary" >&2
  exit 1
}

# --- hexagonrpcd (serves files to the SLPI over FastRPC) -------------------
# The sensor PD on the SLPI reads its sensor registry and board config through
# a FastRPC reverse tunnel.  Without a server on the AP side the registry stays
# empty and every SQL/SSC query comes back with zero sensors, so this binary is
# as essential as libssc itself.
#
# Upstream builds with meson; we compile the sources directly because the
# binary has no external dependencies and the meson test suite would otherwise
# need a build-machine Python (and we only ship the daemon).
HEXAGONRPC_COMMIT=da7a3742ab8d5273a281b70ee11f16fb2cb6a690
retry 4 git clone https://github.com/linux-msm/hexagonrpc.git hexagonrpc
git -C hexagonrpc checkout "$HEXAGONRPC_COMMIT"
# The distro's <misc/fastrpc.h> predates the 'attr' member of struct
# fastrpc_invoke_args that hexagonrpc uses, so take the UAPI header from the
# kernel at a pinned tag instead of vendoring a copy here.
mkdir -p frhdr/misc
curl -fsSL --retry 3 --retry-delay 5 \
  "https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/plain/include/uapi/misc/fastrpc.h?h=v6.17" \
  -o frhdr/misc/fastrpc.h
grep -q 'attr' frhdr/misc/fastrpc.h || { echo "fastrpc.h lacks 'attr'" >&2; exit 1; }
${CROSS}gcc -O2 -D_GNU_SOURCE \
  -I"$WORK/frhdr" \
  -Ihexagonrpc/include \
  -Ihexagonrpc/hexagonrpcd -Ihexagonrpc/hexagonrpcd/interface \
  -Ihexagonrpc/libhexagonrpc -Ihexagonrpc/libhexagonrpc/interface \
  hexagonrpc/hexagonrpcd/*.c hexagonrpc/hexagonrpcd/interface/*.c \
  hexagonrpc/libhexagonrpc/*.c hexagonrpc/libhexagonrpc/interface/remotectl.c \
  -o hexagonrpcd
file hexagonrpcd | grep -q 'aarch64' || { echo "hexagonrpcd is not aarch64" >&2; exit 1; }
install -m 0755 hexagonrpcd "$OUT/sbin/hexagonrpcd"

# --- libssc (pmOS-tested commit) -------------------------------------------
SSC_COMMIT=5e699fc97d92684c6882741fc9f71cb57a33e25b
retry 4 git clone https://codeberg.org/DylanVanAssche/libssc.git libssc
git -C libssc checkout "$SSC_COMMIT"
# Apply the vendored series in order: 0001 makes the test suite and its Python
# mocking server optional, 20251205-PR103 is the pmOS threading fix.
for p in "$REPO"/userspace-patches/libssc/*.patch; do
  [ -f "$p" ] || continue
  echo "applying $p"
  patch -d libssc -p1 --batch --forward < "$p"
done
# -Dtests=false: the test suite needs a Python installation for the build
# machine (python3-embed), which a cross build cannot resolve.
PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig \
  meson setup libssc-build libssc --cross-file aarch64.ini \
    -Dprefix=/usr -Dlibdir=lib/aarch64-linux-gnu -Dtests=false
meson compile -C libssc-build
DESTDIR="$OUT/root" meson install -C libssc-build --no-rebuild
# The generated .pc has prefix=/usr, but the staged library lives under
# $OUT/root/usr.  Rewrite prefix so iio-sensor-proxy's dependency('libssc')
# resolves the headers/libs from the staging tree, not the host root.
SSC_PC="$OUT/root/usr/lib/aarch64-linux-gnu/pkgconfig/libssc.pc"
[ -f "$SSC_PC" ] || { echo "libssc.pc not found at $SSC_PC" >&2; exit 1; }
sed -i "s|^prefix=.*|prefix=$OUT/root/usr|" "$SSC_PC"
cp -a "$OUT/root"/usr/lib/aarch64-linux-gnu/libssc* "$OUT/lib/" 2>/dev/null || true
cp -a "$OUT/root"/usr/include/libssc* "$OUT/include/" 2>/dev/null || true
cp "$SSC_PC" "$OUT/lib/"

# --- iio-sensor-proxy + SSC patches ----------------------------------------
# The SSC patch series (11 patches) is vendored in userspace-patches/ so the
# build is reproducible and does not depend on pmaports history.  They apply
# in order to the pinned upstream commit.
ISP_COMMIT=fe56bdba1243cc5f6a652eb75d11ae1d1957ff7e
retry 4 git clone https://gitlab.freedesktop.org/hadess/iio-sensor-proxy.git iio-sp
git -C iio-sp checkout "$ISP_COMMIT"
for p in "$REPO"/userspace-patches/iio-sensor-proxy/0*.patch; do
  [ -f "$p" ] || continue
  patch -d iio-sp -p1 --batch --forward < "$p"
done

PKG_CONFIG_LIBDIR="$OUT/root/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig" \
  meson setup isp-build iio-sp --cross-file aarch64.ini \
    -Dprefix=/usr -Dssc-support=true
meson compile -C isp-build
# The executable lands next to its sources (isp-build/src/), not at the top of
# the build directory.
ISP_BIN=$(find isp-build -type f -name iio-sensor-proxy | head -1)
[ -n "$ISP_BIN" ] || { echo "iio-sensor-proxy was not built" >&2; exit 1; }
install -m 0755 "$ISP_BIN" "$OUT/bin/iio-sensor-proxy"
# The SSC udev rule is required by hotdogb's rootfs check, so fail here rather
# than silently shipping a sensor stack that never gets permissions.
shopt -s nullglob
rules=(iio-sp/data/80-iio-sensor-proxy*.rules)
[ ${#rules[@]} -gt 0 ] || { echo "no udev rules found" >&2; exit 1; }
cp "${rules[@]}" "$OUT/units/"

( cd "$OUT" && tar czf userspace-tools.tar.gz sbin lib bin units include )
sha256sum "$OUT/userspace-tools.tar.gz"
