#!/usr/bin/env python3
"""
Headless Colab CPU builder for ALINX AX7020 (Zynq-7020) Ez_QPSK Linux image.

Produces in /content/ax7020_out/:
  - u-boot.elf         (U-Boot with embedded AX7020 DTB, ready for local bootgen)
  - uImage             (Linux 6.1 LTS kernel with RTL8211E, USB3320C Host, common USB Wi-Fi drivers)
  - devicetree.dtb     (Compiled AX7020 Ez_QPSK device tree)
  - uramdisk.image.gz  (Buildroot initramfs with Python3, hostapd, dnsmasq, dropbear, siggen_web.py)
  - boot.scr           (U-Boot auto-boot script for FAT32 SD card)
  - build_manifest.txt (Sizes & SHA256 checksums)
"""

import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

WORK = Path("/content/ax7020_build")
OUT_DIR = Path("/content/ax7020_out")
BR_VER = "2024.02.9"
BR_TAR = f"buildroot-{BR_VER}.tar.xz"
BR_URL = f"https://buildroot.org/downloads/{BR_TAR}"
BR_DIR = WORK / f"buildroot-{BR_VER}"
OVERLAY = WORK / "rootfs_overlay"
CONFIG_DIR = WORK / "cfg"

DTS_SRC = Path("/content/ax7020-ez-qpsk.dts")
WEB_SRC = Path("/content/siggen_web.py")


def run(cmd, cwd=None, env=None):
    print(f"\n>>> RUN: {cmd}", flush=True)
    t0 = time.time()
    WORK.mkdir(parents=True, exist_ok=True)
    log_path = WORK / "build.log"
    p = subprocess.Popen(
        cmd,
        shell=True,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        errors="replace",
    )
    lock = threading.Lock()
    state = {"last_line": "(starting...)", "tail": [], "milestones": []}

    def reader():
        with open(log_path, "a", encoding="utf-8", errors="replace") as lf:
            lf.write(f"\n=== CMD: {cmd} ===\n")
            for line in p.stdout:
                lf.write(line)
                s = line.rstrip("\r\n")
                if not s:
                    continue
                with lock:
                    state["last_line"] = s
                    state["tail"].append(s)
                    if len(state["tail"]) > 60:
                        state["tail"].pop(0)
                    if s.startswith(">>>") or "error:" in s.lower() or "fatal:" in s.lower():
                        state["milestones"].append((time.time() - t0, s))

    th = threading.Thread(target=reader, daemon=True)
    th.start()

    last_hb = time.time()
    while p.poll() is None:
        time.sleep(1.0)
        with lock:
            ms = state["milestones"]
            state["milestones"] = []
            last_line = state["last_line"]
        for el, msg in ms:
            print(f"[{el:6.1f}s] {msg}", flush=True)
            last_hb = time.time()
        now = time.time()
        if now - last_hb >= 12.0:
            print(f"[{now - t0:6.1f}s] ... {last_line[:110]}", flush=True)
            last_hb = now

    th.join(timeout=5.0)
    with lock:
        for el, msg in state["milestones"]:
            print(f"[{el:6.1f}s] {msg}", flush=True)
        tail_lines = list(state["tail"])

    rc = p.returncode
    dt = time.time() - t0
    if rc != 0:
        print("\n--- LAST 40 LOG LINES ---", flush=True)
        for tl in tail_lines[-40:]:
            print(tl, flush=True)
        raise RuntimeError(f"Command failed ({rc}) after {dt:.1f}s: {cmd}")
    print(f"<<< OK ({dt:.1f}s)", flush=True)


def install_host_deps():
    run(
        "DEBIAN_FRONTEND=noninteractive apt-get update -qq && "
        "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "
        "sed make binutils build-essential gcc g++ bash patch gzip bzip2 perl tar cpio "
        "unzip rsync file bc findutils wget curl git python3 libssl-dev libgnutls28-dev "
        "device-tree-compiler u-boot-tools flex bison libncurses-dev gawk ccache"
    )


def fetch_buildroot():
    WORK.mkdir(parents=True, exist_ok=True)
    tar_path = WORK / BR_TAR
    if not tar_path.exists():
        run(f"wget -q --show-progress -O {tar_path} {BR_URL}")
    if not BR_DIR.exists():
        run(f"tar -xf {tar_path} -C {WORK}")


def load_build_config():
    config_path = Path(__file__).with_name("linux_build.local.json")
    if not config_path.is_file():
        raise FileNotFoundError(f"Private Linux build configuration required: {config_path}")
    config = json.loads(config_path.read_text(encoding="utf-8"))
    ap_passphrase = config.get("ap_passphrase", "")
    if not 8 <= len(ap_passphrase) <= 63 or not all(" " <= ch <= "~" for ch in ap_passphrase):
        raise ValueError("ap_passphrase must contain 8–63 printable ASCII characters")
    if not config.get("root_password"):
        raise ValueError("root_password is required")
    return config


def prepare_overlay(config):
    if OVERLAY.exists():
        shutil.rmtree(OVERLAY)
    (OVERLAY / "etc/init.d").mkdir(parents=True, exist_ok=True)
    (OVERLAY / "usr/bin").mkdir(parents=True, exist_ok=True)
    (OVERLAY / "opt/ez_qpsk").mkdir(parents=True, exist_ok=True)
    (OVERLAY / "mnt/boot").mkdir(parents=True, exist_ok=True)

    # Copy main Python web controller
    dst_web = OVERLAY / "opt/ez_qpsk/siggen_web.py"
    shutil.copy2(WEB_SRC, dst_web)
    os.chmod(dst_web, 0o755)

    # CLI helper wrapper: `siggen freq 7.0`, `siggen show`, `siggen save`
    siggen_cli = OVERLAY / "usr/bin/siggen"
    siggen_cli.write_text(
        "#!/bin/sh\n"
        "exec python3 /opt/ez_qpsk/siggen_web.py --cli \"$@\"\n",
        encoding="utf-8",
    )
    os.chmod(siggen_cli, 0o755)

    # Default hostapd configuration for the board access point
    (OVERLAY / "etc/hostapd.conf").write_text(
        "interface=wlan0\n"
        "driver=nl80211\n"
        "ssid=EzQPSK-Ctrl\n"
        "hw_mode=g\n"
        "channel=6\n"
        "ieee80211n=1\n"
        "wmm_enabled=1\n"
        "auth_algs=1\n"
        "wpa=2\n"
        f"wpa_passphrase={config['ap_passphrase']}\n"
        "wpa_key_mgmt=WPA-PSK\n"
        "rsn_pairwise=CCMP\n",
        encoding="utf-8",
    )

    # Default dnsmasq configuration for wlan0 AP
    (OVERLAY / "etc/dnsmasq-ap.conf").write_text(
        "interface=wlan0\n"
        "bind-interfaces\n"
        "dhcp-range=192.168.4.10,192.168.4.100,255.255.255.0,12h\n"
        "address=/ezqpsk.local/192.168.4.1\n"
        "address=/ezqpsk.lan/192.168.4.1\n",
        encoding="utf-8",
    )

    # Ensure RTL8710B / RTL8188GU firmware blobs are always present in overlay
    fw_dir = OVERLAY / "lib/firmware/rtlwifi"
    fw_dir.mkdir(parents=True, exist_ok=True)
    fw_base = "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/rtlwifi"
    for fw_name in ("rtl8710bufw_UMC.bin", "rtl8710bufw_SMIC.bin", "rtl8710bufw_UMC_B.bin"):
        dst_fw = fw_dir / fw_name
        if not dst_fw.exists():
            run(f"curl -fsSL -o {dst_fw} {fw_base}/{fw_name} || true")
    if not (fw_dir / "rtl8710bufw_UMC.bin").exists() or (fw_dir / "rtl8710bufw_UMC.bin").stat().st_size < 1000:
        raise RuntimeError("Failed to download required rtl8710bufw_UMC.bin firmware for RTL8188GU!")

    # Background Wi-Fi watcher: auto-switches Realtek CD-ROM mode (0bda:1a2b -> 0bda:b711)
    # and reads an optional STA override from SD /mnt/boot/wifi.conf
    wifi_watch = OVERLAY / "opt/ez_qpsk/wifi_watch.sh"
    wifi_watch.write_text(
        """#!/bin/sh
LOG=/tmp/wifi_ap.log
WIFI_UP=0
LAST_IP=""
echo "[wifi_watch] started (RTL8188GU + usb_modeswitch + STA/AP)" > "$LOG"

# Try loading common USB Wi-Fi drivers proactively if present
for mod in cfg80211 mac80211 rtl8xxxu mt7601u rt2800usb rtl8192cu rtw88_8821cu rtw88_8822bu rtw88_8822cu rtw88_8723du ath9k_htc; do
    modprobe "$mod" 2>/dev/null || true
done

# Default Wi-Fi STA target (overridable via SD /mnt/boot/wifi.conf: MODE=sta|ap, SSID=..., PSK=...)
WIFI_MODE="sta"
STA_SSID=@STA_SSID@
STA_PSK=@STA_PSK@

if [ -b /dev/mmcblk0p1 ]; then
    mkdir -p /mnt/boot
    if mount -t vfat -o ro /dev/mmcblk0p1 /mnt/boot 2>/dev/null; then
        if [ -f /mnt/boot/wifi.conf ]; then
            . /mnt/boot/wifi.conf
            [ -n "$MODE" ] && WIFI_MODE="$MODE"
            [ -n "$SSID" ] && STA_SSID="$SSID"
            [ -n "$PSK" ] && STA_PSK="$PSK"
            echo "[wifi_watch] loaded wifi.conf (MODE=$WIFI_MODE SSID=$STA_SSID)" >> "$LOG"
        fi
        umount /mnt/boot 2>/dev/null || true
    fi
fi

has_usb_id() {
    WANT_V="$1"
    WANT_P="$2"
    for d in /sys/bus/usb/devices/*; do
        if [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ]; then
            V=$(cat "$d/idVendor" 2>/dev/null)
            P=$(cat "$d/idProduct" 2>/dev/null)
            if [ "$V" = "$WANT_V" ] && [ "$P" = "$WANT_P" ]; then
                return 0
            fi
        fi
    done
    return 1
}

ensure_usb_host() {
    if [ -d /sys/bus/platform/devices/ci_hdrc.0 ] && [ ! -e /sys/bus/platform/devices/ci_hdrc.0/driver ]; then
        echo "[wifi_watch] ci_hdrc.0 unbound, pulsing MIO46 and binding..." >> "$LOG"
        for chip in /sys/class/gpio/gpiochip*; do
            if [ -f "$chip/label" ] && grep -qi zynq "$chip/label" 2>/dev/null; then
                BASE=$(cat "$chip/base")
                PIN=$((BASE + 46))
                [ -d "/sys/class/gpio/gpio$PIN" ] || echo "$PIN" > /sys/class/gpio/export 2>/dev/null || true
                if [ -d "/sys/class/gpio/gpio$PIN" ]; then
                    echo out > "/sys/class/gpio/gpio$PIN/direction" 2>/dev/null || true
                    echo 0 > "/sys/class/gpio/gpio$PIN/value" 2>/dev/null || true
                    sleep 1
                    echo 1 > "/sys/class/gpio/gpio$PIN/value" 2>/dev/null || true
                    sleep 1
                fi
                break
            fi
        done
        echo ci_hdrc.0 > /sys/bus/platform/drivers/ci_hdrc/bind >>"$LOG" 2>&1 || true
        sleep 2
    fi
}

while true; do
    ensure_usb_host
    # 1. Auto mode-switch Realtek Windows zero-CD dongles (e.g. RTL8188GU 0bda:1a2b -> 0bda:b711)
    if has_usb_id "0bda" "1a2b"; then
        echo "[wifi_watch] Detected 0bda:1a2b (CD-ROM mode), switching to Wi-Fi NIC..." >> "$LOG"
        if command -v usb_modeswitch >/dev/null 2>&1; then
            usb_modeswitch -KW -v 0bda -p 1a2b >>"$LOG" 2>&1 || true
        fi
        if [ -b /dev/sr0 ] && command -v eject >/dev/null 2>&1; then
            eject /dev/sr0 >>"$LOG" 2>&1 || true
        fi
        sleep 2
        modprobe rtl8xxxu 2>/dev/null || true
    fi

    # 2. If 0bda:b711 is enumerated but wlan0 hasn't appeared yet, ensure rtl8xxxu is loaded
    if [ ! -d /sys/class/net/wlan0 ] && has_usb_id "0bda" "b711"; then
        modprobe rtl8xxxu 2>/dev/null || true
        sleep 1
    fi

    if [ -d /sys/class/net/wlan0 ]; then
        if [ "$WIFI_UP" -eq 0 ]; then
            echo "[wifi_watch] detected wlan0, configuring mode=$WIFI_MODE..." >> "$LOG"
            rfkill unblock all 2>/dev/null || true
            ip link set wlan0 up 2>>"$LOG"
            if [ "$WIFI_MODE" = "sta" ] && [ -n "$STA_SSID" ]; then
                cat > /tmp/wpa.conf <<EOF
ap_scan=1
network={
    ssid="$STA_SSID"
    psk="$STA_PSK"
    scan_ssid=1
    key_mgmt=WPA-PSK
}
EOF
                killall wpa_supplicant udhcpc hostapd dnsmasq 2>/dev/null || true
                wpa_supplicant -B -D nl80211,wext -i wlan0 -c /tmp/wpa.conf >>"$LOG" 2>&1
                udhcpc -i wlan0 -x hostname:ezqpsk -b -p /var/run/udhcpc.wlan0.pid >>"$LOG" 2>&1
                echo "[wifi_watch] STA mode connecting to SSID=$STA_SSID (hostname=ezqpsk)..." >> "$LOG"
            else
                ip addr flush dev wlan0 2>/dev/null || true
                ip addr add 192.168.4.1/24 dev wlan0 2>>"$LOG"
                killall hostapd dnsmasq wpa_supplicant 2>/dev/null || true
                hostapd -B /etc/hostapd.conf >>"$LOG" 2>&1
                if [ $? -eq 0 ]; then
                    dnsmasq -C /etc/dnsmasq-ap.conf >>"$LOG" 2>&1
                    echo "[wifi_watch] AP started at 192.168.4.1" >> "$LOG"
                else
                    echo "[wifi_watch] hostapd failed (card may not support AP)" >> "$LOG"
                fi
            fi
            WIFI_UP=1
            LAST_IP=""
        else
            # Watchdog for STA mode: renew DHCP immediately once link associates
            if [ "$WIFI_MODE" = "sta" ]; then
                CUR_IP=$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
                if [ -n "$CUR_IP" ]; then
                    if [ "$CUR_IP" != "$LAST_IP" ]; then
                        LAST_IP="$CUR_IP"
                        echo "[wifi_watch] CONNECTED to $STA_SSID! IP=$CUR_IP (http://$CUR_IP or http://ezqpsk.local)" >> "$LOG"
                        echo "[Ez_QPSK] Wi-Fi CONNECTED ($STA_SSID): http://$CUR_IP  (or http://ezqpsk.local)" > /dev/ttyPS0 2>/dev/null || true
                    fi
                else
                    if ip link show wlan0 2>/dev/null | grep -q "LOWER_UP"; then
                        if [ -f /var/run/udhcpc.wlan0.pid ]; then
                            kill -USR1 "$(cat /var/run/udhcpc.wlan0.pid)" 2>/dev/null || true
                        else
                            udhcpc -i wlan0 -x hostname:ezqpsk -b -p /var/run/udhcpc.wlan0.pid >>"$LOG" 2>&1
                        fi
                    fi
                fi
            fi
        fi
    else
        if [ "$WIFI_UP" -eq 1 ]; then
            echo "[wifi_watch] wlan0 removed" >> "$LOG"
            killall hostapd dnsmasq wpa_supplicant 2>/dev/null || true
            if [ -f /var/run/udhcpc.wlan0.pid ]; then
                kill "$(cat /var/run/udhcpc.wlan0.pid)" 2>/dev/null || true
                rm -f /var/run/udhcpc.wlan0.pid
            fi
            WIFI_UP=0
            LAST_IP=""
        fi
    fi
    sleep 3
done
""".replace("@STA_SSID@", shlex.quote(config.get("sta_ssid", "")))
   .replace("@STA_PSK@", shlex.quote(config.get("sta_psk", ""))),
        encoding="utf-8",
    )
    os.chmod(wifi_watch, 0o755)

    # Network init script: eth0 DHCP with 192.168.2.99 static fallback + wifi_watch
    s45 = OVERLAY / "etc/init.d/S45netctrl"
    s45.write_text(
        """#!/bin/sh
case "$1" in
  start)
    echo "[S45netctrl] Bringing up eth0 & USB Wi-Fi watcher..."
    ip link set lo up 2>/dev/null || true
    if [ -d /sys/class/net/eth0 ]; then
        ip link set eth0 up 2>/dev/null || true
        (
            # Try DHCP for ~8 seconds; if no DHCP server, assign fallback static IP
            if ! udhcpc -i eth0 -n -q -t 4 -T 2 2>/dev/null; then
                ip addr add 192.168.2.99/24 dev eth0 2>/dev/null || true
                echo "[S45netctrl] eth0 fallback static IP: 192.168.2.99/24"
                # Keep trying DHCP in background in case cable is plugged in later
                udhcpc -i eth0 -b -p /var/run/udhcpc.eth0.pid 2>/dev/null &
            else
                echo "[S45netctrl] eth0 acquired IP via DHCP"
                udhcpc -i eth0 -b -p /var/run/udhcpc.eth0.pid 2>/dev/null &
            fi
        ) &
    fi
    /opt/ez_qpsk/wifi_watch.sh &
    ;;
  stop)
    killall udhcpc hostapd dnsmasq wpa_supplicant 2>/dev/null || true
    ;;
esac
exit 0
""",
        encoding="utf-8",
    )
    os.chmod(s45, 0o755)

    # SigGen Web & GPIO service init script (supports hot-override from SD /mnt/boot/siggen_web.py)
    s99 = OVERLAY / "etc/init.d/S99siggen"
    s99.write_text(
        """#!/bin/sh
case "$1" in
  start)
    SCRIPT="/opt/ez_qpsk/siggen_web.py"
    if [ -b /dev/mmcblk0p1 ]; then
        mkdir -p /mnt/boot
        if mount -t vfat -o ro /dev/mmcblk0p1 /mnt/boot 2>/dev/null; then
            if [ -f /mnt/boot/siggen_web.py ]; then
                cp /mnt/boot/siggen_web.py /tmp/siggen_web.py
                chmod +x /tmp/siggen_web.py
                SCRIPT="/tmp/siggen_web.py"
                echo "[S99siggen] Using SD card override: /mnt/boot/siggen_web.py"
            fi
            umount /mnt/boot 2>/dev/null || true
        fi
    fi
    echo "[S99siggen] Starting Ez_QPSK Web & GPIO Controller..."
    python3 "$SCRIPT" --port 80 >/tmp/siggen_web.log 2>&1 &
    ;;
  stop)
    pkill -f siggen_web.py 2>/dev/null || true
    ;;
esac
exit 0
""",
        encoding="utf-8",
    )
    os.chmod(s99, 0o755)


def write_configs(config):
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    # 1. Kernel config fragment (on top of multi_v7_defconfig: keep Zynq-7000 full stack, trim unrelated SoCs)
    kernel_frag = CONFIG_DIR / "linux.fragment"
    kernel_frag.write_text(
        """# Core Zynq-7000 platform & 1GB DDR support
CONFIG_ARCH_ZYNQ=y
CONFIG_SMP=y
CONFIG_HIGHMEM=y
CONFIG_SERIAL_XILINX_PS_UART=y
CONFIG_SERIAL_XILINX_PS_UART_CONSOLE=y
CONFIG_GPIO_ZYNQ=y
CONFIG_GPIO_SYSFS=y
CONFIG_MMC=y
CONFIG_MMC_SDHCI=y
CONFIG_MMC_SDHCI_PLTFM=y
CONFIG_MMC_SDHCI_OF_ARASAN=y
CONFIG_SPI_ZYNQ_QSPI=y

# Trim unrelated heavy subsystems/SoCs to speed up build & shrink uImage
# CONFIG_DRM is not set
# CONFIG_SOUND is not set
# CONFIG_MEDIA_SUPPORT is not set
# CONFIG_BT is not set
# CONFIG_CAN is not set
# CONFIG_PCI is not set
# CONFIG_ARCH_EXYNOS is not set
# CONFIG_ARCH_IMX is not set
# CONFIG_ARCH_MXC is not set
# CONFIG_ARCH_TEGRA is not set
# CONFIG_ARCH_SUNXI is not set
# CONFIG_ARCH_QCOM is not set
# CONFIG_ARCH_ROCKCHIP is not set
# CONFIG_ARCH_MESON is not set
# CONFIG_ARCH_BCM is not set
# CONFIG_ARCH_OMAP2PLUS is not set
# CONFIG_ARCH_STM32 is not set
# CONFIG_ARCH_RENESAS is not set
# CONFIG_ARCH_AT91 is not set
# CONFIG_ARCH_MVEBU is not set
# CONFIG_ARCH_MEDIATEK is not set
# CONFIG_ARCH_UNIPHIER is not set
# CONFIG_ARCH_VEXPRESS is not set
# CONFIG_ARCH_VIRT is not set

# Allow /dev/mem mmap for AXI-Lite (0x43C00000) & PS GPIO (0xE000A000)
CONFIG_DEVMEM=y
# CONFIG_STRICT_DEVMEM is not set
# CONFIG_IO_STRICT_DEVMEM is not set

# Initramfs + FAT32 SD card support
CONFIG_BLK_DEV_INITRD=y
CONFIG_RD_GZIP=y
CONFIG_VFAT_FS=y
CONFIG_FAT_FS=y
CONFIG_MSDOS_FS=y
CONFIG_NLS=y
CONFIG_NLS_DEFAULT="utf8"
CONFIG_NLS_CODEPAGE_437=y
CONFIG_NLS_ISO8859_1=y
CONFIG_NLS_UTF8=y

# Ethernet PHY (ALINX AX7020 Realtek RTL8211E-VL)
CONFIG_MACB=y
CONFIG_REALTEK_PHY=y

# USB 2.0 Host (Zynq ChipIdea + USB3320C ULPI PHY)
CONFIG_USB=y
CONFIG_USB_SUPPORT=y
CONFIG_USB_EHCI_HCD=y
CONFIG_USB_CHIPIDEA=y
CONFIG_USB_CHIPIDEA_HOST=y
CONFIG_USB_ULPI_BUS=y
CONFIG_USB_PHY=y
CONFIG_NOP_USB_XCEIV=y
CONFIG_SCSI=y
CONFIG_BLK_DEV_SR=y
CONFIG_USB_STORAGE=y

# Wireless core + WPA2 crypto + AP/STA mode
CONFIG_NETDEVICES=y
CONFIG_WLAN=y
CONFIG_CFG80211=y
CONFIG_CFG80211_WEXT=y
CONFIG_MAC80211=y
CONFIG_RFKILL=y
CONFIG_FW_LOADER=y
CONFIG_CRYPTO_AES=y
CONFIG_CRYPTO_CCM=y
CONFIG_CRYPTO_GCM=y
CONFIG_CRYPTO_CMAC=y
CONFIG_CRYPTO_MICHAEL_MIC=y
CONFIG_CRYPTO_ARC4=y

# Common Linux-supported USB Wi-Fi dongle drivers (modules for hotplug)
CONFIG_WLAN_VENDOR_MEDIATEK=y
CONFIG_MT7601U=m

CONFIG_WLAN_VENDOR_RALINK=y
CONFIG_RT2X00=m
CONFIG_RT2800USB=m
CONFIG_RT2800USB_RT33XX=y
CONFIG_RT2800USB_RT35XX=y
CONFIG_RT2800USB_RT3573=y
CONFIG_RT2800USB_RT53XX=y
CONFIG_RT2800USB_RT55XX=y
CONFIG_RT2800USB_UNKNOWN=y

CONFIG_WLAN_VENDOR_REALTEK=y
CONFIG_RTL_CARDS=m
CONFIG_RTL8192CU=m
CONFIG_RTL8XXXU=m
CONFIG_RTL8XXXU_UNTESTED=y
CONFIG_RTW88=m
CONFIG_RTW88_USB=m
CONFIG_RTW88_8821CU=m
CONFIG_RTW88_8822BU=m
CONFIG_RTW88_8822CU=m
CONFIG_RTW88_8723DU=m

CONFIG_WLAN_VENDOR_ATH=y
CONFIG_ATH9K_HTC=m
""",
        encoding="utf-8",
    )

    # 2. U-Boot config fragment: embed DTB inside u-boot.elf, disable SPL (we use local fsbl.elf),
    #    auto-boot from FAT32 mmc 0:1 (boot.scr -> fallback direct fatload)
    uboot_frag = CONFIG_DIR / "uboot.fragment"
    uboot_frag.write_text(
        """CONFIG_OF_EMBED=y
# CONFIG_OF_SEPARATE is not set
# CONFIG_OF_BOARD is not set
CONFIG_LEGACY_IMAGE_FORMAT=y
CONFIG_SYS_BOOTM_LEN=0x4000000
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="if fatload mmc 0:1 0x03000000 boot.scr; then source 0x03000000; else fatload mmc 0:1 0x02080000 uImage && fatload mmc 0:1 0x02000000 devicetree.dtb && fatload mmc 0:1 0x04000000 uramdisk.image.gz && bootm 0x02080000 0x04000000 0x02000000; fi"
CONFIG_BOOTDELAY=2
""",
        encoding="utf-8",
    )

    # 3. Linux 6.5+ moved ARM DTS into vendor subdirs (xilinx/zynq-7000.dtsi),
    #    while U-Boot 2024.01 still uses flat arch/arm/dts/zynq-7000.dtsi.
    dts_copy = CONFIG_DIR / "ax7020-ez-qpsk.dts"
    linux_dts_txt = DTS_SRC.read_text(encoding="utf-8").replace(
        '#include "zynq-7000.dtsi"',
        '#include "xilinx/zynq-7000.dtsi"',
    )
    dts_copy.write_text(linux_dts_txt, encoding="utf-8")

    # 4. Buildroot defconfig
    br_defcfg = CONFIG_DIR / "ax7020_defconfig"
    br_defcfg.write_text(
        f"""BR2_arm=y
BR2_cortex_a9=y
BR2_ARM_ENABLE_NEON=y
BR2_ARM_ENABLE_VFP=y
BR2_ARM_FPU_NEON=y

# Prebuilt Bootlin external ARMv7 glibc toolchain (saves ~20 min!)
BR2_TOOLCHAIN_EXTERNAL=y
BR2_TOOLCHAIN_EXTERNAL_BOOTLIN=y
BR2_TOOLCHAIN_EXTERNAL_BOOTLIN_ARMV7_EABIHF_GLIBC_STABLE=y

# System config
BR2_TARGET_GENERIC_HOSTNAME="ax7020-ezqpsk"
BR2_TARGET_GENERIC_ISSUE="Welcome to ALINX AX7020 Ez_QPSK Linux"
BR2_TARGET_GENERIC_ROOT_PASSWD={json.dumps(config["root_password"], ensure_ascii=False)}
BR2_SYSTEM_DHCP="none"
BR2_ROOTFS_DEVICE_CREATION_DYNAMIC_MDEV=y
BR2_TARGET_GENERIC_GETTY_PORT="ttyPS0"
BR2_TARGET_GENERIC_GETTY_BAUDRATE_115200=y
BR2_ROOTFS_OVERLAY="{OVERLAY}"

# Linux 6.6 LTS kernel (native RTL8188GU / RTL8710BU 0bda:b711 in rtl8xxxu + custom AX7020 DTS)
BR2_LINUX_KERNEL=y
BR2_LINUX_KERNEL_CUSTOM_VERSION=y
BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="6.6.63"
BR2_LINUX_KERNEL_DEFCONFIG="multi_v7"
BR2_LINUX_KERNEL_CONFIG_FRAGMENT_FILES="{kernel_frag}"
BR2_LINUX_KERNEL_UIMAGE=y
BR2_LINUX_KERNEL_UIMAGE_LOADADDR="0x00008000"
BR2_LINUX_KERNEL_DTS_SUPPORT=y
BR2_LINUX_KERNEL_CUSTOM_DTS_PATH="{dts_copy}"

# U-Boot (outputs u-boot.elf with embedded DTB; FSBL comes from local Vitis)
BR2_TARGET_UBOOT=y
BR2_TARGET_UBOOT_BUILD_SYSTEM_KCONFIG=y
BR2_TARGET_UBOOT_CUSTOM_VERSION=y
BR2_TARGET_UBOOT_CUSTOM_VERSION_VALUE="2024.01"
BR2_TARGET_UBOOT_BOARD_DEFCONFIG="xilinx_zynq_virt"
BR2_TARGET_UBOOT_CONFIG_FRAGMENT_FILES="{uboot_frag}"
BR2_TARGET_UBOOT_NEEDS_DTC=y
BR2_TARGET_UBOOT_NEEDS_OPENSSL=y
BR2_TARGET_UBOOT_FORMAT_ELF=y
BR2_TARGET_UBOOT_CUSTOM_MAKEOPTS="DEVICE_TREE=zynq-zed"

# RootFS: RAM-only initramfs for U-Boot (power-loss safe!)
BR2_TARGET_ROOTFS_CPIO=y
BR2_TARGET_ROOTFS_CPIO_GZIP=y
BR2_TARGET_ROOTFS_CPIO_UIMAGE=y
# BR2_TARGET_ROOTFS_TAR is not set

# Python3 (lean standard library for siggen_web.py)
BR2_PACKAGE_PYTHON3=y
# BR2_PACKAGE_PYTHON3_PY_ONLY is not set
BR2_PACKAGE_PYTHON3_PYC_ONLY=y

# Networking, Wi-Fi AP/STA, SSH, USB diagnostics
BR2_PACKAGE_DROPBEAR=y
BR2_PACKAGE_HOSTAPD=y
BR2_PACKAGE_HOSTAPD_DRIVER_NL80211=y
BR2_PACKAGE_DNSMASQ=y
BR2_PACKAGE_IW=y
BR2_PACKAGE_WIRELESS_TOOLS=y
BR2_PACKAGE_WPA_SUPPLICANT=y
BR2_PACKAGE_WPA_SUPPLICANT_NL80211=y
BR2_PACKAGE_IPROUTE2=y
BR2_PACKAGE_USBUTILS=y
BR2_PACKAGE_USB_MODESWITCH=y
BR2_PACKAGE_USB_MODESWITCH_DATA=y
BR2_PACKAGE_BUSYBOX_SHOW_OTHERS=y

# Firmware blobs for common USB Wi-Fi dongles
BR2_PACKAGE_LINUX_FIRMWARE=y
BR2_PACKAGE_LINUX_FIRMWARE_MEDIATEK_MT7601U=y
BR2_PACKAGE_LINUX_FIRMWARE_RALINK_RT2XX=y
BR2_PACKAGE_LINUX_FIRMWARE_RTL_81XX=y
BR2_PACKAGE_LINUX_FIRMWARE_RTL_87XX=y
BR2_PACKAGE_LINUX_FIRMWARE_RTL_88XX=y
BR2_PACKAGE_LINUX_FIRMWARE_ATHEROS_9271=y
""",
        encoding="utf-8",
    )
    return br_defcfg


def build_all(br_defcfg):
    env = os.environ.copy()
    env["FORCE_UNSAFE_CONFIGURE"] = "1"
    # Clean PATH of any entries containing spaces
    env["PATH"] = ":".join(p for p in env.get("PATH", "").split(":") if " " not in p)

    # First configure Buildroot
    shutil.copy2(br_defcfg, BR_DIR / "configs/ax7020_ezqpsk_defconfig")
    run("make ax7020_ezqpsk_defconfig", cwd=BR_DIR, env=env)

    # Sanity-check critical symbols so we never accidentally build a full GCC toolchain from scratch
    cfg_text = (BR_DIR / ".config").read_text(encoding="utf-8")
    must_have = [
        "BR2_TOOLCHAIN_EXTERNAL=y",
        "BR2_TOOLCHAIN_EXTERNAL_BOOTLIN=y",
        "BR2_LINUX_KERNEL=y",
        "BR2_TARGET_UBOOT=y",
        "BR2_PACKAGE_PYTHON3=y",
        "BR2_PACKAGE_HOSTAPD=y",
        "BR2_PACKAGE_DNSMASQ=y",
        "BR2_TARGET_ROOTFS_CPIO_UIMAGE=y",
    ]
    missing = [s for s in must_have if s not in cfg_text]
    if missing:
        raise RuntimeError(f"Buildroot .config missing expected symbols: {missing}")
    print("[OK] Buildroot .config verified (external Bootlin toolchain + Python3 + Wi-Fi AP + U-Boot + Linux 6.1)", flush=True)

    # Step 1: Build Linux & rootfs & u-boot sources, injecting our custom AX7020 DTB into U-Boot
    # Note: zynq-zed.dts inside U-Boot already enables uart1 (MIO48/49), sdhci0 (MIO40..45, CD=MIO47),
    # gem0, and 512MB/1GB DDR (overridden by FSBL & Linux DTB). To make U-Boot match AX7020 1GB DDR &
    # PHY@1 cleanly, we patch U-Boot's zynq-zed.dts after uboot-extract or pass EXT_DTB.
    # Passing EXT_DTB built from linux's ax7020-ez-qpsk.dtb guarantees exact match!
    # So we build linux first to get ax7020-ez-qpsk.dtb, then build everything!
    nproc = os.cpu_count() or 2
    print(f"Detected {nproc} CPU cores on Colab VM", flush=True)

    run(f"make -j{nproc} linux", cwd=BR_DIR, env=env)

    linux_dtb = BR_DIR / "output/images/ax7020-ez-qpsk.dtb"
    if not linux_dtb.exists():
        raise FileNotFoundError(f"Expected Linux DTB not found: {linux_dtb}")

    # Verify Linux 6.6 rtl8xxxu includes RTL8188GU (0xb711) and compiled rtl8xxxu.ko
    rtl_core = list((BR_DIR / "output/build").glob("linux-*/drivers/net/wireless/realtek/rtl8xxxu/rtl8xxxu_core.c"))
    if not rtl_core or "0xb711" not in rtl_core[0].read_text(encoding="utf-8", errors="ignore"):
        raise RuntimeError("Linux rtl8xxxu source does not contain 0xb711 (RTL8188GU)!")
    rtl_ko = list((BR_DIR / "output/build").glob("linux-*/drivers/net/wireless/realtek/rtl8xxxu/rtl8xxxu.ko"))
    if not rtl_ko:
        raise RuntimeError("rtl8xxxu.ko was not built!")
    print(f"[OK] Verified Linux 6.6 rtl8xxxu.ko with RTL8188GU (0bda:b711) support: {rtl_ko[0]}", flush=True)

    # Inject our exact AX7020 DTB as U-Boot's zynq-zed.dts or EXT_DTB
    # Re-run full make with U-Boot using EXT_DTB (wait: OF_EMBED uses arch/arm/dts/zynq-zed.dts,
    # so let's extract uboot and replace zynq-zed.dts with our ax7020-ez-qpsk.dts before compiling uboot!)
    run("make uboot-extract", cwd=BR_DIR, env=env)
    uboot_dirs = list((BR_DIR / "output/build").glob("uboot-*"))
    if not uboot_dirs:
        raise FileNotFoundError("uboot build directory not found after uboot-extract")
    uboot_src = uboot_dirs[0]
    zed_dts = uboot_src / "arch/arm/dts/zynq-zed.dts"
    print(f"Replacing {zed_dts} with AX7020 DTS for OF_EMBED...", flush=True)
    shutil.copy2(DTS_SRC, zed_dts)

    run(f"make -j{nproc}", cwd=BR_DIR, env=env)


def collect_outputs():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    imgs = BR_DIR / "output/images"

    # Build boot.scr
    boot_cmd = WORK / "boot.cmd"
    boot_cmd.write_text(
        'echo "=== ALINX AX7020 Ez_QPSK Linux Boot ==="\n'
        'setenv bootargs "console=ttyPS0,115200 root=/dev/ram0 rw earlyprintk clk_ignore_unused"\n'
        'fatload mmc 0:1 0x02080000 uImage\n'
        'fatload mmc 0:1 0x02000000 devicetree.dtb\n'
        'fatload mmc 0:1 0x04000000 uramdisk.image.gz\n'
        'bootm 0x02080000 0x04000000 0x02000000\n',
        encoding="utf-8",
    )
    run(f"mkimage -c none -A arm -T script -d {boot_cmd} {OUT_DIR / 'boot.scr'}")

    uboot_src_elf = imgs / "u-boot.elf"
    if not uboot_src_elf.exists():
        uboot_src_elf = imgs / "u-boot"
    mapping = {
        uboot_src_elf: OUT_DIR / "u-boot.elf",
        imgs / "uImage": OUT_DIR / "uImage",
        imgs / "ax7020-ez-qpsk.dtb": OUT_DIR / "devicetree.dtb",
        imgs / "rootfs.cpio.uboot": OUT_DIR / "uramdisk.image.gz",
    }

    lines = ["AX7020 Ez_QPSK Linux Build Manifest", "=" * 48]
    total = 0
    for src, dst in mapping.items():
        if not src.exists():
            raise FileNotFoundError(f"Missing build output: {src}")
        shutil.copy2(src, dst)

    for p in sorted(OUT_DIR.iterdir()):
        if p.name == "build_manifest.txt" or not p.is_file():
            continue
        sz = p.stat().st_size
        total += sz
        h = hashlib.sha256(p.read_bytes()).hexdigest()[:16]
        lines.append(f"{p.name:22s}  {sz/1024/1024:6.2f} MB  ({sz:10d} B)  sha256:{h}")
    lines.append("-" * 48)
    lines.append(f"Total (excl. FSBL+BIT): {total/1024/1024:6.2f} MB")
    manifest = "\n".join(lines) + "\n"
    (OUT_DIR / "build_manifest.txt").write_text(manifest, encoding="utf-8")
    print("\n" + manifest, flush=True)


def main():
    if not DTS_SRC.exists() or not WEB_SRC.exists():
        raise FileNotFoundError(f"Missing uploaded inputs: {DTS_SRC} or {WEB_SRC}")
    config = load_build_config()
    subprocess.run("pkill -9 -f 'buildroot-2024' 2>/dev/null || true", shell=True)
    if shutil.which("mkimage") is None or shutil.which("dtc") is None:
        install_host_deps()
    else:
        print("[OK] Host build dependencies already installed.", flush=True)
    fetch_buildroot()
    prepare_overlay(config)
    br_defcfg = write_configs(config)
    build_all(br_defcfg)
    collect_outputs()
    print("\n[SUCCESS] All AX7020 Linux artifacts are ready in /content/ax7020_out", flush=True)


if __name__ == "__main__":
    main()
