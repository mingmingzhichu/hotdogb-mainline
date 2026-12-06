#!/bin/sh
# Build a Debian arm64 rootfs image for the netboot path.
#
# Run as root on a host that can execute arm64 binaries (the CI uses
# qemu-user-static + binfmt-support on an x86_64 runner).
#
#   build_debian_rootfs.sh [rootdir] [output.img] [size]
#
# USERSPACE_TOOLS points at the directory produced by tools/build-userspace.sh
# (its sbin/lib/bin/units subdirs).  CI cross-builds those helpers instead of
# shipping prebuilt binaries in the repo.
set -eu

ROOT=${1:-/tmp/debroot}
IMG=${2:-out/netboot-debian.img}
SIZE=${3:-6G}
SUITE=${SUITE:-trixie}
MIRROR=${MIRROR:-http://deb.debian.org/debian}
# Locale of the graphical session.  Override with ROOTFS_LANG=C.UTF-8 for
# an English desktop.
ROOTFS_LANG=${ROOTFS_LANG:-zh_CN.UTF-8}
USERSPACE_TOOLS=${USERSPACE_TOOLS:-}
case "$ROOTFS_LANG" in
*.*) ;;
*) echo "ROOTFS_LANG must look like zh_CN.UTF-8" >&2; exit 1 ;;
esac
export DEBIAN_FRONTEND=noninteractive

rm -rf "$ROOT"
mkdir -p "$ROOT" "$(dirname "$IMG")"

debootstrap --arch=arm64 --foreign "$SUITE" "$ROOT" "$MIRROR"

# qemu is only needed for the second stage; it is removed from the image later.
cp /usr/bin/qemu-aarch64-static "$ROOT/usr/bin/"
chroot "$ROOT" /debootstrap/debootstrap --second-stage

# Give the chroot a real /proc, /sys and /dev so apt and the maintainer
# scripts do not warn (and behave like a normal system).
mount -t proc proc "$ROOT/proc"
mount -t sysfs sysfs "$ROOT/sys"
mount --bind /dev "$ROOT/dev"
cleanup() {
	umount "$ROOT/dev" 2>/dev/null || true
	umount "$ROOT/sys" 2>/dev/null || true
	umount "$ROOT/proc" 2>/dev/null || true
}
trap cleanup EXIT

cp /etc/resolv.conf "$ROOT/etc/resolv.conf"
mkdir -p "$ROOT/etc/apt/sources.list.d"
printf 'deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] %s %s non-free-firmware\n' \
	"$MIRROR" "$SUITE" > "$ROOT/etc/apt/sources.list.d/non-free-firmware.list"
ROOTFS_LANG="$ROOTFS_LANG" chroot "$ROOT" /bin/bash -c '
set -e
apt-get update
# libprotobuf-c1 is a runtime dependency of the cross-built libssc: nothing
# else in the image pulls it in, and without it iio-sensor-proxy exits
# immediately with "libprotobuf-c.so.1: cannot open shared object file".
#
# network-manager is here for the desktop, not for the boot: the phosh Wi-Fi
# panel and its top-bar toggle talk to NetworkManager over libnm, and NM is
# only a Recommends of phosh.  With --no-install-recommends the image used to
# ship firmware-atheros, wpa_supplicant and a working wlan0 that phosh could
# neither see nor configure.
apt-get install -y --no-install-recommends \
	openssh-server systemd-sysv \
	phosh phosh-osk-stub squeekboard gnome-console greetd zram-tools \
	phosh-mobile-settings phosh-plugins phosh-mobile-tweaks \
	gnome-control-center \
	gnome-session-bin gnome-settings-daemon libglib2.0-bin \
	mesa-utils libgl1-mesa-dri mesa-vulkan-drivers vulkan-tools \
	libegl-mesa0 libgles2 libgbm1 \
	wpasupplicant iw wireless-regdb firmware-atheros network-manager \
	alsa-ucm-conf alsa-utils \
	iio-sensor-proxy libprotobuf-c1 \
	modemmanager gnss-share libqmi-utils geoclue-2.0 \
	locales fonts-noto-cjk fonts-noto-color-emoji \
	hunspell-en-us \
	ibus ibus-libpinyin ibus-gtk3 ibus-gtk4 \
	sudo dconf-cli \
	ca-certificates \
	rmtfs tqftpserv
apt-get clean
'

ROOTFS_LANG="$ROOTFS_LANG" chroot "$ROOT" /bin/bash -c '
set -e
echo hotdogb > /etc/hostname
printf "127.0.0.1 localhost\n127.0.1.1 hotdogb\n" > /etc/hosts
echo "root:root" | chpasswd

# Normal desktop account.  Phosh runs as this user; root keeps the serial
# console and the SSH login the test scripts use.
useradd -m -s /bin/bash \
	-G sudo,video,render,audio,input,netdev,plugdev mmzc
echo "mmzc:0717" | chpasswd

# The kernel is built with CONFIG_CFG80211_REQUIRE_SIGNED_REGDB, so cfg80211
# only accepts a regulatory.db signed by the keys compiled into the kernel
# tree.  The Debian alternatives point at a copy signed with Debian keys,
# verification
# fails ("loaded regulatory.db is malformed or signature is missing"), the
# domain stays country 00, and in country 00 every 5 GHz channel is marked
# PASSIVE-SCAN: the card may listen but not transmit, so association can
# never complete no matter the password or signal.  wireless-regdb ships both
# variants; select the upstream-signed pair.
for f in regulatory.db regulatory.db.p7s; do
	if [ -e "/lib/firmware/$f-upstream" ]; then
		ln -sf "/lib/firmware/$f-upstream" "/lib/firmware/$f"
	fi
done
# Even with a valid database the default stays country 00, where 5 GHz is
# passive-only.  Seed the domain at module load so an interface can transmit
# on 5 GHz without anyone having to run "iw reg set" by hand.
mkdir -p /etc/modprobe.d
printf "options cfg80211 ieee80211_regdom=CN\n" \
	> /etc/modprobe.d/cfg80211-regdom.conf

mkdir -p /etc/systemd/network
cat > /etc/systemd/network/10-usb0.network <<EOF
[Match]
Type=ether
Driver=u_ether

[Network]
Address=172.16.42.1/24
EOF

# usb0 carries the NBD rootfs.  NetworkManager adopts every ethernet device
# it finds, and once it owns usb0 it renumbers it away from 172.16.42.1/24:
# the root filesystem disappears mid-boot and the board hangs with nothing on
# screen.  Keep usb0 unmanaged so systemd-networkd, which owns the unit above,
# stays the only thing configuring it.  wlan0 is left managed on purpose.
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/99-hotdogb-usb0.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:usb0
EOF

mkdir -p /etc/ssh/sshd_config.d
printf "PermitRootLogin yes\nPasswordAuthentication yes\n" \
	> /etc/ssh/sshd_config.d/00-hotdogb.conf
ssh-keygen -A

mkdir -p /etc/systemd/system/getty.target.wants
ln -sf /lib/systemd/system/serial-getty@.service \
	/etc/systemd/system/getty.target.wants/serial-getty@ttyGS0.service

cat > /etc/fstab <<EOF
/dev/nbd0  /      ext4  defaults,noatime  0 1
proc       /proc  proc  defaults          0 0
sysfs      /sys   sysfs defaults          0 0
devtmpfs   /dev   devtmpfs mode=0755,nosuid 0 0
EOF

chmod 644 /etc/systemd/network/10-usb0.network \
	/etc/NetworkManager/conf.d/99-hotdogb-usb0.conf \
	/etc/ssh/sshd_config.d/00-hotdogb.conf /etc/fstab /etc/hostname

# The device kernel has no binfmt_misc; mask the units instead of leaving
# systemd degraded at every boot.
ln -sf /dev/null /etc/systemd/system/proc-sys-fs-binfmt_misc.mount
ln -sf /dev/null /etc/systemd/system/systemd-binfmt.service

# The initramfs already assigned 172.16.42.1 to usb0.  Letting networkd
# reconfigure the link flaps it and kills the NBD connection that carries
# the root filesystem.
ln -sf /dev/null /etc/systemd/system/systemd-networkd.service
ln -sf /dev/null /etc/systemd/system/systemd-networkd.socket
ln -sf /dev/null /etc/systemd/system/systemd-networkd-wait-online.service

# Phosh on the panel, started by greetd on tty1.  Phosh is much lighter
# than Plasma Mobile, which is unusable when the root filesystem lives on
# NBD over USB 2.0.
mkdir -p /etc/greetd
cat > /etc/greetd/config.toml <<EOF
[terminal]
vt = 1

[default_session]
command = "phosh-session"
user = "mmzc"
EOF
systemctl enable greetd
# The first phoc start after boot regularly loses a race with the display
# controller: it exits without a message, greetd logs
#   check_children: greeter exited without creating a session
# and nothing brings the session back, so the phone sits on a black screen
# while the system itself is fine.  A manual "systemctl restart greetd"
# always fixes it, so retry automatically instead.
mkdir -p /etc/systemd/system/greetd.service.d
cat > /etc/systemd/system/greetd.service.d/10-retry.conf <<EOF
[Service]
Restart=always
RestartSec=3
EOF
# phosh finds the keyboard through sm.puri.OSK0: the name on the session bus
# plus the sm.puri.OSK0.desktop entry, both managed by the Phosh-OSK
# alternatives group.  trixie ships two providers, and the Debian/Mobian
# default is phosh-osk-stub (Stevia): readable key sizes, a symbols layer, an
# emoji layout, a terminal layout and word completion.  squeekboard stays
# installed so update-alternatives can still switch back.
OSK_DESKTOP=/usr/share/applications/sm.puri.OSK0.desktop
[ -x /usr/bin/phosh-osk-stub ] || {
	echo "phosh-osk-stub missing: the OSK would fall back to squeekboard" >&2
	exit 1; }
OSK_ALT=$(update-alternatives --query Phosh-OSK 2>/dev/null \
	| sed -n "s/^Alternative: //p" | grep -i OskStub | head -n 1)
if [ -n "$OSK_ALT" ]; then
	update-alternatives --set Phosh-OSK "$OSK_ALT"
else
	# No alternatives group: point the desktop entry at the stub by hand.
	rm -f "$OSK_DESKTOP"
	ln -s /usr/share/phosh-osk-stub/mobi.phosh.OskStub.desktop "$OSK_DESKTOP"
fi
# D-Bus activation must name the same provider, otherwise the first toggle
# spawns squeekboard behind the alternatives choice.
cat > /usr/share/dbus-1/services/sm.puri.OSK0.service <<EOF
[D-BUS Service]
Name=sm.puri.OSK0
Exec=/usr/bin/phosh-osk-stub
EOF
chmod 644 /usr/share/dbus-1/services/sm.puri.OSK0.service
# The Debian preset already enables NetworkManager, but the image must not
# depend on that: without the daemon running, phosh has no Wi-Fi at all.
command -v NetworkManager >/dev/null || {
	echo "NetworkManager binary missing; phosh would have no Wi-Fi" >&2
	exit 1; }
systemctl enable NetworkManager 2>/dev/null || true
systemctl enable zramswap 2>/dev/null || true
systemctl set-default graphical.target

# --- GNSS / GPS (MPSS Location service over QRTR) -------------------------
# GPS runs in MPSS, which publishes the Location service (QMI 16) on QRTR
# once hotdogb-radio.sh brings MPSS up.  ModemManager >= 1.23 talks to that
# service over D-Bus; gnss-share in "mm" mode reads NMEA from ModemManager
# and shares it on a socket for geoclue/clients.  All manual: starting
# before MPSS is up just fails, so leave these disabled at boot.
cat > /etc/gnss-share.conf <<EOF
# GPS is in MPSS; use the ModemManager driver (QMI Location over QRTR).
device_driver="mm"
socket="/var/run/gnss-share.sock"
group="geoclue"
agps_directory="/var/cache/gnss-share"
EOF
chmod 644 /etc/gnss-share.conf
# Configure the MPSS GNSS engine once the Location service is up.  Manual
# one-shot; run after `hotdogb-radio.sh start` reaches MPSS running.
cat > /usr/local/sbin/hotdogb-gps-setup <<SETUPEOF
#!/bin/sh
# One-time GNSS setup over the MPSS Location service (QRTR).
set -e
qmicli -d qrtr://0 --loc-set-engine-lock=mt
qmicli -d qrtr://0 --loc-set-nmea-types=all
echo "GNSS engine configured; start gnss-share + ModemManager to read NMEA"
SETUPEOF
chmod 755 /usr/local/sbin/hotdogb-gps-setup

# --- locale and input method -------------------------------------------
# The shipped session runs in Chinese; ROOTFS_LANG=C.UTF-8 gives an
# English desktop instead.
if [ "$ROOTFS_LANG" != "C.UTF-8" ]; then
	loc=${ROOTFS_LANG%%.*}
	enc=${ROOTFS_LANG#*.}
	sed -i "s/^# *${loc}\.${enc} ${enc}/${loc}.${enc} ${enc}/" /etc/locale.gen
	grep -q "^${loc}\.${enc} ${enc}" /etc/locale.gen || \
		echo "${loc}.${enc} ${enc}" >> /etc/locale.gen
	locale-gen
fi
printf 'LANG=%s\n' "$ROOTFS_LANG" > /etc/locale.conf
update-locale LANG="$ROOTFS_LANG"

# PAM reads /etc/environment for every session, including the one greetd
# starts, so LANG reaches Phosh without a shell profile.
#
# GTK_IM_MODULE must NOT be exported here.  A GTK application with an explicit
# IM module bypasses wayland text-input-v3, so phoc never learns that a text
# field took focus and the on-screen keyboard refuses to unfold - which is
# exactly the "type into the box and nothing happens" symptom.  phosh-osk-stub
# documents the empty module as the requirement for automatic fold/unfold.
# ibus stays installed and auto-started; a hardware keyboard user can still get
# pinyin by launching the app as: GTK_IM_MODULE=ibus <app>
cat > /etc/environment <<EOF
LANG=$ROOTFS_LANG
EOF

# IBus has to be started by the session.  squeekboard commits text
# directly and never goes through an IM context, so this is what makes
# pinyin work on an external keyboard.
mkdir -p /etc/xdg/autostart
cat > /etc/xdg/autostart/ibus-daemon.desktop <<EOF
[Desktop Entry]
Type=Application
Name=IBus
Comment=Start the IBus input method daemon
Exec=ibus-daemon -drx
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
chmod 644 /etc/xdg/autostart/ibus-daemon.desktop

# Make libpinyin a system-wide input source, otherwise it only shows up
# after adding it by hand in the settings dialog.
mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
cat > /etc/dconf/db/local.d/00-input-sources <<EOF
[org/gnome/desktop/input-sources]
sources=[("xkb", "us"), ("ibus", "libpinyin")]
EOF

# squeekboard is installed but phosh only spawns it while this key is true,
# and the GNOME default is false because a desktop normally has a real
# keyboard.  Without it the phone shows no on-screen keyboard at all when a
# text field takes focus.
cat > /etc/dconf/db/local.d/10-desktop <<EOF
[org/gnome/desktop/a11y/applications]
screen-keyboard-enabled=true
EOF

dconf update

# The image is built against the upstream mirror (debootstrap is fastest
# there on the CI runner), but it ships pointing at the Tsinghua mirror:
# the phone reaches the network through the USB link and often has to
# install packages on a slow, high-latency connection.
mkdir -p /etc/apt/sources.list.d
cat > /etc/apt/sources.list.d/debian.sources <<EOF
Types: deb
URIs: https://mirrors.tuna.tsinghua.edu.cn/debian
Suites: trixie trixie-updates
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: https://mirrors.tuna.tsinghua.edu.cn/debian-security
Suites: trixie-security
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
rm -f /etc/apt/sources.list
rm -f /etc/apt/sources.list.d/non-free-firmware.list

rm -f /usr/bin/qemu-aarch64-static
rm -rf /var/lib/apt/lists/*
'

install -m 0755 "$(dirname "$0")/hotdogb-audio.sh" \
	"$ROOT/usr/local/sbin/hotdogb-audio"

# Adreno 640 firmware for the msm/freedreno stack.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
FIRMWARE="$SCRIPT_DIR/../firmware"
install -d "$ROOT/lib/firmware/qcom/sm8150"
install -m 0644 "$FIRMWARE/qcom/a630_sqe.fw" "$ROOT/lib/firmware/qcom/"
install -m 0644 "$FIRMWARE/qcom/a640_gmu.bin" "$ROOT/lib/firmware/qcom/"
install -m 0644 "$FIRMWARE/qcom/sm8150/a640_zap.mbn" \
	"$ROOT/lib/firmware/qcom/sm8150/"

# Device-specific firmware is kept locally in this Git-ignored directory.
# Set HOTDOGB_FIRMWARE_BACKUP to use another directory containing firmware_mnt/.
FIRMWARE_BACKUP=${HOTDOGB_FIRMWARE_BACKUP:-"$SCRIPT_DIR/../firmware"}
LOCAL_FIRMWARE="$FIRMWARE_BACKUP/firmware_mnt"
if [ -d "$LOCAL_FIRMWARE" ]; then
	for file in modem.mbn modem.mdt modem.b00 modem.b31 wlanmdsp.mbn \
		bdwlan.bin slpi.mdt adsp.mdt; do
		if [ ! -f "$LOCAL_FIRMWARE/$file" ]; then
			echo "missing local firmware: $LOCAL_FIRMWARE/$file" >&2
			exit 1
		fi
	done

	MODEM_FW="$ROOT/lib/firmware/qcom/sm8150/oneplus7"
	ATH10K_FW="$ROOT/lib/firmware/ath10k/WCN3990/hw1.0"
	install -d "$MODEM_FW" "$ATH10K_FW"
	# DTS asks for the verified single-file modem.mbn.  The handset's split
	# modem.mdt + bXX image is kept alongside it as a fallback, but it makes
	# MPSS crash-loop roughly every 40 s on this device, so do not point the
	# DTS at it.
	install -m 0644 "$LOCAL_FIRMWARE"/modem.mbn "$MODEM_FW/"
	install -m 0644 "$LOCAL_FIRMWARE"/modem.mdt \
		"$LOCAL_FIRMWARE"/modem.b* "$MODEM_FW/"
	install -m 0644 "$LOCAL_FIRMWARE"/wlanmdsp.mbn \
		"$LOCAL_FIRMWARE"/slpi.* "$LOCAL_FIRMWARE"/*.jsn "$MODEM_FW/"
	install -m 0644 "$LOCAL_FIRMWARE"/adsp.* "$ROOT/lib/firmware/qcom/sm8150/"
	install -m 0644 "$LOCAL_FIRMWARE"/wlanmdsp.mbn "$ATH10K_FW/"
	install -m 0644 "$LOCAL_FIRMWARE/bdwlan.bin" "$ATH10K_FW/board.bin"
	echo "included local OnePlus 7T modem, WLAN, SLPI and ADSP firmware"

	# The three userspace services MPSS needs all consume device-specific data
	# that used to be copied off the UFS partitions at runtime (initramfs
	# /init).  Bake it into the rootfs instead so the netboot path does not
	# depend on by-partlabel links or a persist mount:
	#   tqftpserv -> /var/lib/tqftpserv   (wlan_mac.bin, bdwlan.bin, wlan/*)
	#   rmtfs     -> /var/lib/hotdogb/rmtfs (EFS partitions, -o directory mode)
	# Sources are dumped once from the device and kept git-ignored here.
	DATA_DIR="$FIRMWARE_BACKUP"
	[ -d "$DATA_DIR/persist-wlan" ] && \
		install -d "$ROOT/var/lib/tqftpserv" && \
		cp -a "$DATA_DIR/persist-wlan"/. "$ROOT/var/lib/tqftpserv/" && \
		chmod -R a+rX "$ROOT/var/lib/tqftpserv"
	if [ -d "$DATA_DIR/rmtfs-efs" ]; then
		install -d "$ROOT/var/lib/hotdogb/rmtfs"
		# rmtfs -o expects these exact names (the /init mapping).
		for pair in "modemst1:modem_fs1" "modemst2:modem_fs2" \
			    "fsg:modem_fsg" "fsc:modem_fsc"; do
			src=${pair%%:*}; dst=${pair##*:}
			[ -f "$DATA_DIR/rmtfs-efs/$src.img" ] || {
				echo "missing EFS dump: $DATA_DIR/rmtfs-efs/$src.img" >&2
				exit 1
			}
			install -m 0644 "$DATA_DIR/rmtfs-efs/$src.img" \
				"$ROOT/var/lib/hotdogb/rmtfs/$dst"
		done
	fi
	# ath10k probes board-2.bin before board.bin.  The Debian firmware-atheros
	# copy is a generic image that fails with "invalid length for board ie_id
	# 0"; ship the one verified on this handset instead.
	if [ -f "$DATA_DIR/wifi-board/board-2.bin" ]; then
		install -m 0644 "$DATA_DIR/wifi-board/board-2.bin" \
			"$ATH10K_FW/board-2.bin"
	fi
	echo "baked tqftpserv readwrite data + rmtfs EFS + board-2.bin into rootfs"

	# Radio service chain.  The initramfs radio section is skipped under
	# hotdogb.netboot=1, so on a netbooted Debian nothing starts MPSS unless
	# hotdogb-radio.service is started explicitly.  pd-mapper is the only
	# missing piece (Debian does not package it), so ship the statically
	# linked aarch64 binary.
	#
	# rmtfs.service is masked: it runs `rmtfs -r -P -s`, i.e. read-only on the
	# real partitions, and it is enabled at boot.  The modem writes into EFS
	# while coming up, and with a read-only store wlan_process never finishes
	# its init ("grace timer expired" every ~40 s).  hotdogb-radio.sh serves a
	# writable copy of the baked EFS dump from tmpfs instead, so the boot-time
	# read-only instance must not exist at all.
	rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/rmtfs.service"
	ln -sf /dev/null "$ROOT/etc/systemd/system/rmtfs.service"
	# The unit is manual-only and guarded by ConditionPathExists on the
	# firmware, so it cannot start MPSS at boot.
	install -d "$ROOT/usr/local/sbin"
	if [ -n "$USERSPACE_TOOLS" ]; then
		# CI cross-builds pd-mapper (not in Debian).  rmtfs/tqftpserv
		# come from the Debian packages installed above.
		install -m 0755 "$USERSPACE_TOOLS/sbin/pd-mapper" \
			"$ROOT/usr/local/sbin/pd-mapper"
		# qrtr-lookup is how hotdogb-radio.sh `wifi` waits for the WLFW
		# service before probing ath10k; a too-early probe drops the SoC
		# into EDL (verified 2026-11-27).
		[ -f "$USERSPACE_TOOLS/sbin/qrtr-lookup" ] && \
			install -m 0755 "$USERSPACE_TOOLS/sbin/qrtr-lookup" \
				"$ROOT/usr/local/sbin/qrtr-lookup"
		# hexagonrpcd serves the sensor registry to the SLPI: it is what
		# turns an empty SSC registry into an enumerable sensor list.
		install -m 0755 "$USERSPACE_TOOLS/sbin/hexagonrpcd" \
			"$ROOT/usr/local/sbin/hexagonrpcd"
		# libssc + SSC-enabled iio-sensor-proxy (sensor data via SLPI).
		[ -d "$USERSPACE_TOOLS/lib" ] && \
			cp -a "$USERSPACE_TOOLS/lib"/. "$ROOT/usr/lib/aarch64-linux-gnu/"
		[ -f "$USERSPACE_TOOLS/bin/iio-sensor-proxy" ] && \
			install -m 0755 "$USERSPACE_TOOLS/bin/iio-sensor-proxy" \
				"$ROOT/usr/bin/iio-sensor-proxy"
		# The Debian unit runs /usr/libexec/iio-sensor-proxy, which is the
		# stock build without libssc.  Putting the cross-built one only in
		# /usr/bin leaves the service running a binary that cannot see the
		# SSC at all, so shadow the packaged copy as well.
		if [ -f "$USERSPACE_TOOLS/bin/iio-sensor-proxy" ]; then
			install -d "$ROOT/usr/libexec"
			install -m 0755 "$USERSPACE_TOOLS/bin/iio-sensor-proxy" \
				"$ROOT/usr/libexec/iio-sensor-proxy"
		fi
		# And the unit hardens the service with an address-family allowlist
		# that predates libssc: without AF_QIPCRTR the daemon reports
		# "QRTR bus unavailable" and exits before touching the SLPI.
		install -d "$ROOT/etc/systemd/system/iio-sensor-proxy.service.d"
		cat > "$ROOT/etc/systemd/system/iio-sensor-proxy.service.d/10-ssc.conf" <<'EOF'
[Service]
RestrictAddressFamilies=AF_UNIX AF_LOCAL AF_NETLINK AF_QIPCRTR
EOF
		[ -d "$USERSPACE_TOOLS/units" ] && \
			cp -a "$USERSPACE_TOOLS/units"/. "$ROOT/usr/lib/udev/rules.d/"
		ldconfig -r "$ROOT" 2>/dev/null || true
	else
		echo "USERSPACE_TOOLS not set: radio helpers and sensor stack omitted" >&2
	fi
	install -m 0755 "$SCRIPT_DIR/hotdogb-radio.sh" \
		"$ROOT/usr/local/sbin/hotdogb-radio.sh"
	install -m 0644 "$SCRIPT_DIR/hotdogb-radio.service" \
		"$ROOT/etc/systemd/system/hotdogb-radio.service"
	# The SSC sensor stack needs a FastRPC file server (hexagonrpcd) plus the
	# per-device registry from the persist partition; see hotdogb-sensors.sh.
	install -m 0755 "$SCRIPT_DIR/hotdogb-sensors.sh" \
		"$ROOT/usr/local/sbin/hotdogb-sensors.sh"
	install -m 0644 "$SCRIPT_DIR/hotdogb-sensors.service" \
		"$ROOT/etc/systemd/system/hotdogb-sensors.service"
	# The SLPI sensor PD asks the host, over FastRPC, for its board config
	# (/vendor/etc/sensors/config/*.json plus the registry load list).  Those
	# files sit in the super partition, which mainline cannot mount, so they
	# ship here and hotdogb-sensors.sh copies them into the FastRPC tree.
	install -d "$ROOT/usr/share/hotdogb/sensors"
	cp -a "$SCRIPT_DIR/../firmware/vendor-sensors/config" \
		"$ROOT/usr/share/hotdogb/sensors/"
	install -m 0644 "$SCRIPT_DIR/../firmware/vendor-sensors/sns_reg_config" \
		"$ROOT/usr/share/hotdogb/sensors/sns_reg_config"
	# ath10k_snoc talks to the WLAN firmware through the QMI service that SLPI
	# provides and pd-mapper advertises.  Loading it at boot, before that chain
	# exists, panics the kernel at probe time, so keep udev from autoloading it;
	# hotdogb-radio.sh runs modprobe itself once SLPI + pd-mapper are up
	# ('blacklist' does not block an explicit modprobe).
	mkdir -p "$ROOT/etc/modprobe.d"
	cat > "$ROOT/etc/modprobe.d/hotdogb-ath10k.conf" <<'EOF'
blacklist ath10k_snoc
EOF
	chmod 644 "$ROOT/etc/modprobe.d/hotdogb-ath10k.conf"
	echo "installed hotdogb-radio (manual start) + userspace tools"
elif [ -n "${HOTDOGB_FIRMWARE_BACKUP:-}" ]; then
	echo "firmware backup not found: $FIRMWARE_BACKUP" >&2
	exit 1
else
	echo "warning: local device firmware omitted; populate firmware/firmware_mnt or set HOTDOGB_FIRMWARE_BACKUP" >&2
fi

# The mounts must be gone before mke2fs walks the tree.
cleanup
trap - EXIT

truncate -s "$SIZE" "$IMG"
mke2fs -q -t ext4 -F -L hotdogb-root -d "$ROOT" "$IMG"

# The script runs with sudo; give the image back to the invoking user so
# the later xz/sha256sum steps (which run unprivileged) can own the output.
if [ -n "${SUDO_UID:-}" ]; then
	chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$IMG"
fi
echo "wrote $IMG ($(du -h "$IMG" | cut -f1))"
