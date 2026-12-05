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
# Where the arm64 development packages are unpacked.  They are never installed
# into dpkg: see the note at the install step for why.
SYSROOT=${SYSROOT:-/opt/hotdogb-a64}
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
  libc6-dev-arm64-cross
  # No :arm64 packages here.  They cannot be installed on an amd64 host, and
  # attempting to satisfy them with stubs breaks the host's own libc6-dev /
  # python3 -- see the sysroot unpacking below.
  # protoc-c is a native tool but libssc regenerates its protobuf sources.
  # protobuf-c-compiler is installed separately with dpkg below: its noble
  # package depends on the pre-t64 libprotobuf32/libprotoc32 names, which
  # makes apt reject the whole install transaction.
  protobuf-compiler
  meson ninja-build pkg-config
  # Build-time helpers must be runnable on the runner itself, so this one is
  # deliberately the native build, not :arm64.  glib-compile-resources and
  # friends are x86_64 programs invoked during the cross build; the arm64
  # copies belong to a sysroot that cannot execute them.
  libglib2.0-dev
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

  # The arm64 development chain cannot be installed here at all.  Every one of
  # these packages Depends: libc6-dev:arm64 / python3 / pkgconf, none of which
  # can exist on an amd64 host; faking them with stubs makes apt believe the
  # *host's* libc6-dev and python3 have gone missing, which then takes down
  # build-essential, clang and every other native package.  Unpack the .debs
  # into a private sysroot instead and leave dpkg's database alone.
  sudo rm -rf "$SYSROOT"
  sudo mkdir -p "$SYSROOT"
  (
    cd /tmp
    rm -f ./*_arm64.deb
    apt-get download \
      libglib2.0-dev:arm64 libffi-dev:arm64 \
      libmount-dev:arm64 libblkid-dev:arm64 libpcre2-dev:arm64 \
      libselinux1-dev:arm64 zlib1g-dev:arm64 libgirepository-2.0-0:arm64 \
      libsepol-dev:arm64 libgudev-1.0-dev:arm64 libudev-dev:arm64 \
      libsystemd-dev:arm64 \
      libpolkit-gobject-1-dev:arm64 libqmi-glib-dev:arm64 \
      libqrtr-glib-dev:arm64 libmbim-glib-dev:arm64 \
      libprotobuf-c-dev:arm64 liblzma-dev:arm64
    # A -dev package carries only the headers and an unversioned .so symlink;
    # the shared object it points at belongs to the matching runtime package,
    # and *that* one has dependencies of its own -- libsystemd.so.0 pulls in
    # libcap2, libgcrypt20, liblz4-1 and libzstd1, none of which any .pc file
    # mentions.  A hand-written list always stops one layer short, and the gap
    # only shows up much later as a pile of undefined references at link time.
    # Walk the Depends closure instead, for a few rounds.
    _rt_seen=" "
    _rt_want="libglib2.0-0t64 libgio-2.0-0t64 libqrtr-glib0 libqmi-glib5 \
              libmbim-glib4 libprotobuf-c1 libgudev-1.0-0 \
              libpolkit-gobject-1-0 libselinux1 libsepol2 libpcre2-8-0 \
              libffi8 libmount1 libblkid1 zlib1g liblzma5 libsystemd0 \
              libudev1"
    for _rt_round in 1 2 3 4; do
      _rt_next=""
      for rt in $_rt_want; do
        case "$_rt_seen" in *" $rt "*) continue ;; esac
        _rt_seen="$_rt_seen$rt "
        apt-get download "$rt:arm64" >/dev/null 2>&1 || continue
        # Everything the runtime package itself needs, minus version
        # constraints and alternatives.  Base libraries are skipped: the
        # cross toolchain already provides libc, and dropping an arm64 libc
        # into the sysroot would shadow it.
        for _d in $(dpkg-deb -f "./${rt}_"*.deb Depends 2>/dev/null |
                      sed -e 's/([^)]*)//g' -e 's/|/ /g' -e 's/,/ /g'); do
          case "$_d" in
            libc6*|libc-dev*|libgcc*|gcc-*-base|base-files|linux-libc-dev|\
            libstdc++*|dpkg*|debconf*) continue ;;
          esac
          _rt_next="$_rt_next $_d"
        done
      done
      _rt_want="$_rt_next"
      [ -n "$_rt_want" ] || break
      echo "runtime closure round $_rt_round:$(echo $_rt_want | wc -w) more"
    done
    set -- ./*_arm64.deb
    [ -e "$1" ] || { echo "no arm64 .deb files were downloaded" >&2; exit 1; }
    for d in "$@"; do
      sudo dpkg-deb -x "$d" "$SYSROOT"
    done
    rm -f ./*_arm64.deb
  )
  # Point each .pc at the sysroot so pkg-config emits absolute paths inside it;
  # the host's /usr is never written to.
  #
  # The two -E rules after the prefix rewrite keep the *build-time tools* on
  # the host.  Rewriting prefix drags ${bindir} along with it, so
  # glib_compile_resources would become $SYSROOT/usr/bin/glib-compile-resources
  # -- an arm64 binary on a machine that cannot execute it, and the path does
  # not even exist because only the -dev half was unpacked.  meson refuses that
  # outright ("glib_compile_resources contains erroneous value").  These tools
  # are build machine tools and must stay at /usr/bin on the runner.  Assigning
  # again later in the file wins, which is why this is an append-style edit.
  sudo find "$SYSROOT" -name '*.pc' -exec sed -i -E \
      -e "s|^prefix=/usr|prefix=$SYSROOT/usr|" \
      -e "s|^libdir=/usr|libdir=$SYSROOT/usr|" \
      -e "s|^includedir=/usr|includedir=$SYSROOT/usr|" \
      -e 's|^([a-z_0-9]+)=\$\{bindir\}/|\1=/usr/bin/|' \
      -e 's|^([a-z_0-9]+)=\$\{libdir\}/glib-2\.0/glib-compile-schemas|\1=/usr/bin/glib-compile-schemas|' \
      {} +
  echo "arm64 sysroot ready at $SYSROOT"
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
  # The .pc rewrite points glib's build-time tools at /usr/bin; that is only
  # correct if the native glib really is installed, which happens just above.
  # Checking any earlier tests a system state that does not exist yet.
  # glib-compile-resources itself lives in libglib2.0-dev-bin, which
  # libglib2.0-dev pulls in; if the batch was rejected, install it on its own.
  command -v glib-compile-resources >/dev/null 2>&1 ||
    sudo apt-get install -y --no-install-recommends libglib2.0-dev-bin || true
  for t in glib-compile-resources glib-compile-schemas glib-genmarshal \
           glib-mkenums gdbus-codegen; do
    command -v "$t" >/dev/null 2>&1 || {
      echo "host build tool $t is missing (libglib2.0-dev-bin)"; exit 1; }
  done
  # The cross build needs every one of these .pc files; fail loudly here
  # instead of with a confusing meson error later.  Note the QMI/MBIM modules
  # ship as qmi-glib.pc / mbim-glib.pc -- the package is called
  # libqmi-glib-dev but the pkg-config module is not.
  SYSPC="$SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig"
  SYSPC_SHARE="$SYSROOT/usr/share/pkgconfig"
  # Verify with pkg-config rather than by looking for the .pc file: a .pc can
  # exist and still be unusable when its Requires: chain is broken, and meson
  # reports exactly that as "Dependency not found, tried pkgconfig".
  PKG_CONFIG_LIBDIR="$SYSPC:$SYSPC_SHARE" pkg-config --exists gio-unix-2.0 || {
    echo "gio-unix-2.0 is not usable from the sysroot"; exit 1; }
  for pc in glib-2.0 gudev-1.0 libudev libsystemd polkit-gobject-1 \
            qrtr-glib qmi-glib mbim-glib libprotobuf-c; do
    # --print-errors matters: plain --exists fails completely silently, which
    # turns a missing transitive dependency into an unexplained "not found".
    if ! err=$(PKG_CONFIG_LIBDIR="$SYSPC:$SYSPC_SHARE" \
                 pkg-config --print-errors --exists "$pc" 2>&1); then
      echo "pkg-config cannot use $pc:"
      echo "  ${err:-no diagnostic}"
      echo "--- .pc files present in the sysroot ---"
      find "$SYSROOT" -name '*.pc' | sed "s|$SYSROOT||" | sort
      exit 1
    fi
    echo "  $pc ok ($(PKG_CONFIG_LIBDIR="$SYSPC:$SYSPC_SHARE" \
                        pkg-config --modversion "$pc"))"
  done

  # pkg-config only proves the .pc graph is intact; it says nothing about the
  # libraries themselves.  Resolve every -l that the build will emit and make
  # sure a matching .so or .a exists in the sysroot now, so a missing runtime
  # package fails here with its own name instead of as
  # "ld: cannot find -lqrtr-glib" forty seconds into the link.
  SYSLIB="$SYSROOT/usr/lib/aarch64-linux-gnu"
  echo "=== cross-link sanity ==="
  LINK_MISSING=""
  for pc in glib-2.0 gio-unix-2.0 gudev-1.0 libudev libsystemd \
            polkit-gobject-1 qrtr-glib qmi-glib mbim-glib libprotobuf-c; do
    for l in $(PKG_CONFIG_LIBDIR="$SYSPC:$SYSPC_SHARE" \
                 pkg-config --libs-only-l "$pc" 2>/dev/null); do
      n=${l#-l}
      # -e follows symlinks on purpose: a -dev package ships libfoo.so as a
      # link to the SONAME that only the runtime package provides, so a
      # dangling link must count as missing -- that is exactly the
      # "cannot find -lfoo" the linker would report much later.
      if [ ! -e "$SYSLIB/lib$n.so" ] && [ ! -e "$SYSLIB/lib$n.a" ]; then
        LINK_MISSING="$LINK_MISSING $n($pc)"
      fi
    done
  done
  # Report every gap at once; failing on the first one costs a full CI round
  # trip per missing library, and they are always discovered in a batch.
  if [ -n "$LINK_MISSING" ]; then
    echo "  sysroot cannot satisfy:$LINK_MISSING"
    for e in $LINK_MISSING; do
      n=${e%%(*}
      if [ -L "$SYSLIB/lib$n.so" ]; then
        echo "  lib$n.so is a dangling link to $(readlink "$SYSLIB/lib$n.so")"
        echo "    -> the runtime package holding that SONAME was not unpacked"
      else
        echo "  lib$n.so does not exist at all"
      fi
    done
    exit 1
  fi
  echo "  every -l resolves inside the sysroot"

  # iio-sensor-proxy's meson asks for dependency('udev').  That .pc ships in
  # the arch-independent /usr/share/pkgconfig with a native libdir; libudev-dev
  # for arm64 has the right layout, so expose it under the name meson knows.
  sudo cp "$SYSPC/libudev.pc" "$SYSPC/udev.pc"
  # meson.build also reads udev_dep.get_pkgconfig_variable('udevdir').
  echo 'udevdir=/lib/udev' | sudo tee -a "$SYSPC/udev.pc" >/dev/null
fi

# Everything downstream resolves arm64 dependencies out of the private sysroot.
export SYSROOT
export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig"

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
# No [properties] sys_root here: the .pc files inside $SYSROOT already carry
# absolute paths (their prefix was rewritten), so meson gets the right -I/-L
# without gcc being told to relocate the whole toolchain sysroot.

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
    CFLAGS="-O2 -I$QRTR_INC -I$SYSROOT/usr/include $cflags" \
    LDFLAGS="-static -L$QRTR_A_DIR -L$SYSROOT/usr/lib/aarch64-linux-gnu $ldlibs" "$bin"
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
PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig" \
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

PKG_CONFIG_LIBDIR="$OUT/root/usr/lib/aarch64-linux-gnu/pkgconfig:$SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig" \
  meson setup isp-build iio-sp --cross-file aarch64.ini \
    -Dprefix=/usr -Dssc-support=true \
    -Dudevrulesdir=/usr/lib/udev/rules.d \
    -Dsystemdsystemunitdir=/usr/lib/systemd/system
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
