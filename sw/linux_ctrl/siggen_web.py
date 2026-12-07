#!/usr/bin/env python3
"""
Ez_QPSK Unified Linux Controller & Pocket Test Instrument Web UI (AX7020 / Zynq-7020)

Features (v2.1):
- Direct AXI4-Lite control & telemetry of pl_ctrl_axi_lite @ 0x43C00000 via /dev/mem
- Full parity with baremetal sw/siggen_ctrl/main.c (8 presets, QPSK/Sine/DC/Idle,
  frequency/amplitude/Vpp/Vrms/gain/DC/TX/RX/BER/Selftest)
- Hardware 48-bit PRBS7 BER Test Engine (up to 1e-9 / 1e-10+ with auto-stop target gate)
- On-chip 8192x32-bit BRAM Snapshot Capture:
    * Raw ADC waveform up to 16,384 samples (163.84 us @ 100 MSPS, 6.1 kHz FFT bin)
    * Post-carrier QPSK I/Q constellation up to 8,192 symbols (with EVM % & SNR dB)
    * Post-timing (pre-carrier) I/Q points up to 8,192 symbols
- One-click CSV data export (ADC raw waveform, Constellation I/Q, BER Test Report)
- PS GPIO KEY1/KEY2 (MIO50/51) preset switching & LED1/LED2 (MIO0/13) ternary
  indicator via /dev/mem (0xE000A000), synced in real time with the Web UI
- Power-loss-safe persistent config on FAT32 SD card (/dev/mmcblk0p1)
- Mobile-first single-page Web UI (port 80, zero external CDN dependencies)
"""

import argparse
import email.utils
import http.server
import io
import json
import math
import mmap
import os
import random
import socket
import socketserver
import struct
import subprocess
import sys
import threading
import time
import urllib.parse

# ---------------------------------------------------------------------------
# Hardware constants (aligned with RTL/top/pl_ctrl_axi_lite.v v2.1)
# ---------------------------------------------------------------------------
PL_CTRL_BASE = 0x43C00000
REG_CTRL0_OFF      = 0x00
REG_AMP_OFF        = 0x04
REG_FREQ_OFF       = 0x08
REG_DC_OFF         = 0x0C
REG_VERSION_OFF    = 0x10
REG_RX_STAT_OFF    = 0x14
REG_FREQ_WORD_OFF  = 0x18
REG_ADC_STAT_OFF   = 0x1C
REG_BER_CTRL_OFF   = 0x20
REG_BER_TGT_LO_OFF = 0x24
REG_BER_TGT_HI_OFF = 0x28
REG_BER_BITS_LO    = 0x2C
REG_BER_BITS_HI    = 0x30
REG_BER_ERRS_OFF   = 0x34
REG_BER_FRAMES_OFF = 0x38
REG_BER_LOSS_OFF   = 0x3C
REG_CAP_CTRL_OFF   = 0x40
REG_CAP_ADDR_OFF   = 0x44
REG_CAP_DATA_OFF   = 0x48
REG_BER_MS_OFF     = 0x4C

PL_CTRL_MAGIC      = 0x5150
EXPECTED_VERSION   = 0x00020001

CTRL0_TX_MODE_SH   = 2
CTRL0_QPSK_MODE_SH = 6

TX_MODE_PRBS = 0
TX_MODE_SINE = 1
TX_MODE_DC   = 2
TX_MODE_IDLE = 3

MODE_NAMES = {
    TX_MODE_PRBS: "PRBS (QPSK)",
    TX_MODE_SINE: "SINE (CW)",
    TX_MODE_DC:   "DC",
    TX_MODE_IDLE: "IDLE (0V)",
}

# Zynq PS GPIO0 register map
GPIO0_BASE         = 0xE000A000
GPIO_DATA_0_OFF    = 0x040
GPIO_DATA_RO_1_OFF = 0x064
GPIO_DIRM_0_OFF    = 0x204
GPIO_OEN_0_OFF     = 0x208
GPIO_DIRM_1_OFF    = 0x244

PIN_LED1    = 0
PIN_LED2    = 13
PIN_KEY1_B1 = 50 - 32
PIN_KEY2_B1 = 51 - 32

# Calibration constants
DAC_FS_VPP_MV    = 22000.0
ADC_FS_VPP_V     = 2.0        # AD9215 nominal 2.0 Vpp full scale (10-bit 0..1023)
DAC_MID_CODE     = 2048
SINE_AMP_MAX     = 2047
QPSK_REF_GAIN_Q8 = 1536.0
QPSK_REF_VRMS_MV = 4690.0
FCLK_HZ          = 100000000.0
SYM_RATE_HZ      = 2000000.0
PHASE_INC_7MHZ   = 0x11EB85

SD_DEV         = "/dev/mmcblk0p1"
SD_MNT         = "/mnt/boot"
STATE_FILENAME = "siggen_state.json"

PRESETS = [
    {
        "slot_id": 1,
        "name": "TX PRBS 1V RMS",
        "cfg": dict(tx_en=1, rx_en=0, tx_mode=TX_MODE_PRBS, ber_en=0, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=328, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 2,
        "name": "TX PRBS 2V RMS",
        "cfg": dict(tx_en=1, rx_en=0, tx_mode=TX_MODE_PRBS, ber_en=0, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=655, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 3,
        "name": "TX PRBS 3V RMS",
        "cfg": dict(tx_en=1, rx_en=0, tx_mode=TX_MODE_PRBS, ber_en=0, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=983, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 4,
        "name": "TX PRBS Default (~4.69V RMS)",
        "cfg": dict(tx_en=1, rx_en=0, tx_mode=TX_MODE_PRBS, ber_en=0, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=1536, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 5,
        "name": "RX External + BER SPI",
        "cfg": dict(tx_en=0, rx_en=1, tx_mode=TX_MODE_PRBS, ber_en=1, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=1536, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 6,
        "name": "BER SPI Selftest (0 BER)",
        "cfg": dict(tx_en=0, rx_en=0, tx_mode=TX_MODE_PRBS, ber_en=1, ber_selftest=1,
                    qpsk_mode_sel=2, tx_gain_q8=1536, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 7,
        "name": "Loopback PRBS + BER (Optimal)",
        "cfg": dict(tx_en=1, rx_en=1, tx_mode=TX_MODE_PRBS, ber_en=1, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=900, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
    {
        "slot_id": 8,
        "name": "Sine CW 7.0 MHz (~13.4 Vpp)",
        "cfg": dict(tx_en=1, rx_en=1, tx_mode=TX_MODE_SINE, ber_en=0, ber_selftest=0,
                    qpsk_mode_sel=2, tx_gain_q8=1536, sine_amp=1247,
                    sine_phase_inc=PHASE_INC_7MHZ, dc_code=DAC_MID_CODE),
    },
]


def clamp(val, lo, hi):
    return max(lo, min(hi, val))


def to_s16(val):
    val &= 0xFFFF
    return val - 0x10000 if val >= 0x8000 else val


def to_s32(val):
    val &= 0xFFFFFFFF
    return val - 0x100000000 if val >= 0x80000000 else val


def run_cmd(cmd, timeout=3):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, timeout=timeout)
        return p.returncode, p.stdout.strip()
    except Exception as exc:
        return -1, str(exc)


# ---------------------------------------------------------------------------
# /dev/mem low-level page mapper (with simulation fallback on non-Zynq PC)
# ---------------------------------------------------------------------------
class MemPage:
    def __init__(self, base_addr, simulate=False):
        self.base_addr = base_addr
        self.simulate = simulate
        self.fd = None
        self.mm = None
        self.sim_regs = {}
        if not simulate:
            try:
                self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
                self.mm = mmap.mmap(
                    self.fd, 4096, mmap.MAP_SHARED,
                    mmap.PROT_READ | mmap.PROT_WRITE, offset=base_addr
                )
            except OSError:
                self.simulate = True
                if self.fd is not None:
                    os.close(self.fd)
                    self.fd = None

    def read32(self, off):
        if self.simulate:
            return self.sim_regs.get(off, 0)
        return struct.unpack_from("<I", self.mm, off)[0]

    def write32(self, off, val):
        val &= 0xFFFFFFFF
        if self.simulate:
            self.sim_regs[off] = val
            return
        struct.pack_into("<I", self.mm, off, val)

    def close(self):
        if self.mm is not None:
            self.mm.close()
        if self.fd is not None:
            os.close(self.fd)


def compute_constellation_metrics(pts_i, pts_q):
    n = len(pts_i)
    if n == 0:
        return {"count": 0, "evm_pct": 0.0, "snr_db": 0.0, "mean_mag": 0.0, "dc_i": 0.0, "dc_q": 0.0}
    mean_i = sum(pts_i) / n
    mean_q = sum(pts_q) / n
    abs_i = sum(abs(x) for x in pts_i) / n
    abs_q = sum(abs(y) for y in pts_q) / n
    ref = 0.5 * (abs_i + abs_q)
    if ref < 1e-6:
        return {"count": n, "evm_pct": 100.0, "snr_db": 0.0, "mean_mag": 0.0,
                "dc_i": round(mean_i, 1), "dc_q": round(mean_q, 1)}
    err_sq = 0.0
    ref_sq = 0.0
    for x, y in zip(pts_i, pts_q):
        ri = ref if x >= 0 else -ref
        rq = ref if y >= 0 else -ref
        di = x - ri
        dq = y - rq
        err_sq += di * di + dq * dq
        ref_sq += ri * ri + rq * rq
    evm = math.sqrt(err_sq / ref_sq) if ref_sq > 0 else 1.0
    snr_db = -20.0 * math.log10(max(evm, 1e-6))
    return {
        "count": n,
        "evm_pct": round(evm * 100.0, 2),
        "snr_db": round(snr_db, 2),
        "mean_mag": round(ref * math.sqrt(2.0), 1),
        "dc_i": round(mean_i, 1),
        "dc_q": round(mean_q, 1),
    }


def compute_adc_metrics(samples):
    n = len(samples)
    if n == 0:
        return {"count": 0, "min": 0, "max": 0, "span": 0, "vpp": 0.0, "mean": 0.0, "rms_v": 0.0, "clip": 0}
    mn = min(samples)
    mx = max(samples)
    mean = sum(samples) / n
    var = sum((x - mean) ** 2 for x in samples) / n
    clip = sum(1 for x in samples if x <= 2 or x >= 1021)
    span = mx - mn
    vpp = span / 1023.0 * ADC_FS_VPP_V
    rms_v = math.sqrt(var) / 1023.0 * ADC_FS_VPP_V
    return {
        "count": n,
        "min": mn,
        "max": mx,
        "span": span,
        "vpp": round(vpp, 3),
        "mean": round(mean, 1),
        "rms_v": round(rms_v, 3),
        "clip": clip,
    }


class PlController:
    def __init__(self, simulate=False):
        self.lock = threading.RLock()
        self.pl = MemPage(PL_CTRL_BASE, simulate=simulate)
        self.gpio = MemPage(GPIO0_BASE, simulate=simulate)
        if self.pl.simulate:
            self.pl.write32(REG_DC_OFF, (PL_CTRL_MAGIC << 16) | DAC_MID_CODE)
            self.pl.write32(REG_VERSION_OFF, EXPECTED_VERSION)

        self.cur_slot = 1
        self.custom_override = False
        self.dirty = False
        self.last_saved_ts = None
        self.last_save_msg = "Boot default"
        self.cfg = dict(PRESETS[0]["cfg"])

        # Simulation state for local preview
        self.sim_ber = {
            "running": False,
            "done": False,
            "selftest": False,
            "target_bits": 1000000000,
            "start_t": 0.0,
            "total_bits": 0,
            "err_bits": 0,
            "frames": 0,
            "loss_cnt": 0,
            "elapsed_ms": 0,
        }
        # Cached latest captures for CSV export
        self.last_adc_capture = None
        self.last_iq_capture = None

        self.gpio_sysfs = {}
        self._init_gpio()
        self._load_boot_state()

    def _find_zynq_gpio_base(self):
        root = "/sys/class/gpio"
        if not os.path.isdir(root):
            return None
        try:
            for name in sorted(os.listdir(root)):
                if not name.startswith("gpiochip"):
                    continue
                chip_dir = os.path.join(root, name)
                lbl_path = os.path.join(chip_dir, "label")
                base_path = os.path.join(chip_dir, "base")
                if not (os.path.isfile(lbl_path) and os.path.isfile(base_path)):
                    continue
                with open(lbl_path, "r", encoding="utf-8", errors="replace") as f:
                    lbl = f.read().strip().lower()
                if "zynq" in lbl or "e000a000" in lbl:
                    with open(base_path, "r", encoding="utf-8") as f:
                        return int(f.read().strip())
        except Exception:
            pass
        return None

    def _export_sysfs_pin(self, num, direction):
        pdir = f"/sys/class/gpio/gpio{num}"
        if not os.path.isdir(pdir):
            with open("/sys/class/gpio/export", "w", encoding="utf-8") as f:
                f.write(str(num))
        with open(os.path.join(pdir, "direction"), "w", encoding="utf-8") as f:
            f.write(direction)
        return os.path.join(pdir, "value")

    def _init_gpio(self):
        if self.gpio.simulate:
            return
        # Prefer Linux /sys/class/gpio so zynq-gpio runtime PM keeps GPIO0 clock alive
        base = self._find_zynq_gpio_base()
        if base is not None:
            try:
                self.gpio_sysfs["led1"] = self._export_sysfs_pin(base + PIN_LED1, "out")
                self.gpio_sysfs["led2"] = self._export_sysfs_pin(base + PIN_LED2, "out")
                self.gpio_sysfs["key1"] = self._export_sysfs_pin(base + 32 + PIN_KEY1_B1, "in")
                self.gpio_sysfs["key2"] = self._export_sysfs_pin(base + 32 + PIN_KEY2_B1, "in")
                return
            except Exception:
                self.gpio_sysfs.clear()
        # Fallback to direct /dev/mem GPIO0 register access
        try:
            led_mask = (1 << PIN_LED1) | (1 << PIN_LED2)
            dirm0 = self.gpio.read32(GPIO_DIRM_0_OFF)
            oen0 = self.gpio.read32(GPIO_OEN_0_OFF)
            self.gpio.write32(GPIO_DIRM_0_OFF, dirm0 | led_mask)
            self.gpio.write32(GPIO_OEN_0_OFF, oen0 | led_mask)

            key_mask = (1 << PIN_KEY1_B1) | (1 << PIN_KEY2_B1)
            dirm1 = self.gpio.read32(GPIO_DIRM_1_OFF)
            self.gpio.write32(GPIO_DIRM_1_OFF, dirm1 & (~key_mask))
        except Exception:
            pass

    def set_leds(self, led1_on, led2_on):
        if self.gpio.simulate:
            return
        if self.gpio_sysfs:
            try:
                # AX7020 PS LED1/LED2 are active-low
                with open(self.gpio_sysfs["led1"], "w", encoding="utf-8") as f:
                    f.write("0" if led1_on else "1")
                with open(self.gpio_sysfs["led2"], "w", encoding="utf-8") as f:
                    f.write("0" if led2_on else "1")
                return
            except Exception:
                pass
        try:
            val = self.gpio.read32(GPIO_DATA_0_OFF)
            if led1_on:
                val &= ~(1 << PIN_LED1)
            else:
                val |= (1 << PIN_LED1)
            if led2_on:
                val &= ~(1 << PIN_LED2)
            else:
                val |= (1 << PIN_LED2)
            self.gpio.write32(GPIO_DATA_0_OFF, val)
        except Exception:
            pass

    def read_keys(self):
        if self.gpio.simulate:
            return False, False
        if self.gpio_sysfs:
            try:
                with open(self.gpio_sysfs["key1"], "r", encoding="utf-8") as f:
                    k1 = f.read().strip() == "0"
                with open(self.gpio_sysfs["key2"], "r", encoding="utf-8") as f:
                    k2 = f.read().strip() == "0"
                return k1, k2
            except Exception:
                pass
        try:
            ro1 = self.gpio.read32(GPIO_DATA_RO_1_OFF)
            k1 = ((ro1 >> PIN_KEY1_B1) & 1) == 0
            k2 = ((ro1 >> PIN_KEY2_B1) & 1) == 0
            return k1, k2
        except Exception:
            return False, False

    def pl_online(self):
        r3 = self.pl.read32(REG_DC_OFF)
        magic = (r3 >> 16) & 0xFFFF
        return (magic == PL_CTRL_MAGIC), magic

    def has_telemetry(self):
        if self.pl.simulate:
            return True
        return self.pl.read32(REG_VERSION_OFF) == EXPECTED_VERSION

    def apply_hw(self):
        c = self.cfg
        reg0 = (
            ((1 if c["tx_en"] else 0) << 0)
            | ((1 if c["rx_en"] else 0) << 1)
            | ((c["tx_mode"] & 3) << CTRL0_TX_MODE_SH)
            | ((1 if c["ber_en"] else 0) << 4)
            | ((1 if c["ber_selftest"] else 0) << 5)
            | ((c["qpsk_mode_sel"] & 3) << CTRL0_QPSK_MODE_SH)
        )
        reg1 = ((c["sine_amp"] & 0x0FFF) << 16) | (c["tx_gain_q8"] & 0xFFFF)
        reg2 = c["sine_phase_inc"] & 0x00FFFFFF
        reg3 = c["dc_code"] & 0x0FFF
        if self.pl.simulate:
            reg3 |= (PL_CTRL_MAGIC << 16)

        self.pl.write32(REG_AMP_OFF, reg1)
        self.pl.write32(REG_FREQ_OFF, reg2)
        self.pl.write32(REG_DC_OFF, reg3)
        self.pl.write32(REG_CTRL0_OFF, reg0)

    def _mount_sd(self, rw=False):
        if self.pl.simulate or not os.path.exists(SD_DEV):
            return False, "SD device not present"
        os.makedirs(SD_MNT, exist_ok=True)
        subprocess.run(["umount", SD_MNT], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        opts = "rw,sync,umask=000" if rw else "ro"
        rc, out = run_cmd(["mount", "-t", "vfat", "-o", opts, SD_DEV, SD_MNT], timeout=5)
        if rc != 0:
            return False, out or "mount failed"
        return True, "ok"

    def _umount_sd(self):
        if self.pl.simulate:
            return
        try:
            os.sync()
        except Exception:
            pass
        subprocess.run(["umount", SD_MNT], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def _load_boot_state(self):
        with self.lock:
            loaded = False
            ok, _ = self._mount_sd(rw=False)
            if ok:
                try:
                    path = os.path.join(SD_MNT, STATE_FILENAME)
                    if os.path.isfile(path):
                        with open(path, "r", encoding="utf-8") as f:
                            data = json.load(f)
                        self._apply_dict(data, mark_dirty=False)
                        self.last_save_msg = "Restored from SD card"
                        loaded = True
                except Exception as exc:
                    self.last_save_msg = f"SD restore failed: {exc}"
                finally:
                    self._umount_sd()
            if not loaded:
                self.cur_slot = 1
                self.cfg = dict(PRESETS[0]["cfg"])
                self.custom_override = False
                self.dirty = False
                self.apply_hw()

    def save_to_sd(self):
        with self.lock:
            payload = {
                "cur_slot": self.cur_slot,
                "custom_override": self.custom_override,
                "cfg": self.cfg,
                "saved_at": time.strftime("%Y-%m-%d %H:%M:%S"),
            }
            if self.pl.simulate:
                self.dirty = False
                self.last_saved_ts = payload["saved_at"]
                self.last_save_msg = "Simulated save OK"
                return True, self.last_save_msg

            ok, err = self._mount_sd(rw=True)
            if not ok:
                self.last_save_msg = f"Save failed: {err}"
                return False, self.last_save_msg
            try:
                tmp_path = os.path.join(SD_MNT, STATE_FILENAME + ".tmp")
                dst_path = os.path.join(SD_MNT, STATE_FILENAME)
                with open(tmp_path, "w", encoding="utf-8") as f:
                    json.dump(payload, f, indent=2)
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(tmp_path, dst_path)
                os.sync()
                self.dirty = False
                self.last_saved_ts = payload["saved_at"]
                self.last_save_msg = f"Saved to SD ({STATE_FILENAME})"
                return True, self.last_save_msg
            except Exception as exc:
                self.last_save_msg = f"Save error: {exc}"
                return False, self.last_save_msg
            finally:
                self._umount_sd()

    def clear_saved_sd(self):
        with self.lock:
            if not self.pl.simulate:
                ok, _ = self._mount_sd(rw=True)
                if ok:
                    try:
                        p = os.path.join(SD_MNT, STATE_FILENAME)
                        if os.path.exists(p):
                            os.remove(p)
                        os.sync()
                    finally:
                        self._umount_sd()
            self.load_slot(1, mark_dirty=False)
            self.last_save_msg = "Reset to factory Slot 1"
            return True, self.last_save_msg

    def _apply_dict(self, data, mark_dirty=True):
        slot = int(data.get("cur_slot", self.cur_slot))
        self.cur_slot = clamp(slot, 1, len(PRESETS))
        self.custom_override = bool(data.get("custom_override", False))
        raw_cfg = data.get("cfg", {})
        c = dict(self.cfg)
        for key, lo, hi in [
            ("tx_en", 0, 1), ("rx_en", 0, 1), ("tx_mode", 0, 3),
            ("ber_en", 0, 1), ("ber_selftest", 0, 1), ("qpsk_mode_sel", 0, 3),
            ("tx_gain_q8", 0, 4095), ("sine_amp", 0, SINE_AMP_MAX),
            ("dc_code", 0, 4095),
        ]:
            if key in raw_cfg:
                c[key] = clamp(int(raw_cfg[key]), lo, hi)
        if "sine_phase_inc" in raw_cfg:
            c["sine_phase_inc"] = int(raw_cfg["sine_phase_inc"]) & 0x00FFFFFF
        self.cfg = c
        self.dirty = mark_dirty
        self.apply_hw()

    def load_slot(self, slot_id, mark_dirty=True):
        with self.lock:
            slot_id = clamp(int(slot_id), 1, len(PRESETS))
            self.cur_slot = slot_id
            self.cfg = dict(PRESETS[slot_id - 1]["cfg"])
            self.custom_override = False
            self.dirty = mark_dirty
            self.apply_hw()
            return True, f"Loaded Slot {slot_id}: {PRESETS[slot_id - 1]['name']}"

    def exec_command(self, line):
        parts = line.strip().split()
        if not parts:
            return True, "empty"
        tok1 = parts[0].lower()
        tok2 = parts[1].lower() if len(parts) > 1 else None

        with self.lock:
            if tok1 in ("show", "stat", "status"):
                return True, "ok"
            if tok1 == "save":
                return self.save_to_sd()
            if tok1 == "reset":
                return self.clear_saved_sd()
            if tok2 is None:
                return False, f"Missing argument for '{tok1}'"

            if tok1 == "slot":
                s = int(tok2)
                if s < 1 or s > len(PRESETS):
                    return False, f"slot must be 1..{len(PRESETS)}"
                return self.load_slot(s)
            if tok1 == "mode":
                if tok2 in ("prbs", "qpsk"):
                    self.cfg["tx_mode"] = TX_MODE_PRBS
                    self.cfg["tx_en"] = 1
                elif tok2 in ("sine", "cw"):
                    self.cfg["tx_mode"] = TX_MODE_SINE
                    self.cfg["tx_en"] = 1
                elif tok2 == "dc":
                    self.cfg["tx_mode"] = TX_MODE_DC
                    self.cfg["tx_en"] = 1
                elif tok2 in ("off", "idle"):
                    self.cfg["tx_en"] = 0
                else:
                    return False, f"Unknown mode '{tok2}'"
            elif tok1 == "freq":
                mhz = float(tok2)
                if mhz < 0.0001 or mhz > 45.0:
                    return False, "freq must be 0.0001..45.0 MHz"
                word = int(round(mhz * 1e6 / FCLK_HZ * 16777216.0))
                self.cfg["sine_phase_inc"] = word & 0x00FFFFFF
            elif tok1 == "amp":
                self.cfg["sine_amp"] = clamp(int(tok2), 0, SINE_AMP_MAX)
            elif tok1 == "vpp":
                vpp = clamp(float(tok2), 0.0, 22.0)
                self.cfg["sine_amp"] = clamp(int(round(vpp / 22.0 * 2047.5)), 0, SINE_AMP_MAX)
                self.cfg["tx_mode"] = TX_MODE_SINE
                self.cfg["tx_en"] = 1
            elif tok1 == "vrms":
                vrms = max(0.0, float(tok2))
                if self.cfg["tx_mode"] == TX_MODE_SINE:
                    vpp = clamp(vrms * math.sqrt(2.0) * 2.0, 0.0, 22.0)
                    self.cfg["sine_amp"] = clamp(int(round(vpp / 22.0 * 2047.5)), 0, SINE_AMP_MAX)
                else:
                    g = int(round(vrms * 1000.0 / QPSK_REF_VRMS_MV * QPSK_REF_GAIN_Q8))
                    self.cfg["tx_gain_q8"] = clamp(g, 0, 4095)
                self.cfg["tx_en"] = 1
            elif tok1 == "gain":
                self.cfg["tx_gain_q8"] = clamp(int(tok2), 0, 4095)
            elif tok1 == "dc":
                self.cfg["dc_code"] = clamp(int(tok2), 0, 4095)
                self.cfg["tx_mode"] = TX_MODE_DC
                self.cfg["tx_en"] = 1
            elif tok1 == "dcv":
                v = clamp(float(tok2), -11.0, 11.0)
                self.cfg["dc_code"] = clamp(int(round(2048.0 + v / 11.0 * 2047.5)), 0, 4095)
                self.cfg["tx_mode"] = TX_MODE_DC
                self.cfg["tx_en"] = 1
            elif tok1 == "tx":
                self.cfg["tx_en"] = 1 if int(tok2) != 0 else 0
            elif tok1 == "rx":
                self.cfg["rx_en"] = 1 if int(tok2) != 0 else 0
            elif tok1 == "ber":
                self.cfg["ber_en"] = 1 if int(tok2) != 0 else 0
            elif tok1 == "self":
                self.cfg["ber_selftest"] = 1 if int(tok2) != 0 else 0
                if self.cfg["ber_selftest"]:
                    self.cfg["ber_en"] = 1
            elif tok1 == "qpsk_mode":
                self.cfg["qpsk_mode_sel"] = clamp(int(tok2), 0, 3)
            else:
                return False, f"Unknown command '{tok1}'"

            self.custom_override = True
            self.dirty = True
            self.apply_hw()
            return True, f"Applied: {line.strip()}"

    # -----------------------------------------------------------------------
    # Hardware BER Engine & Telemetry (v2.1)
    # -----------------------------------------------------------------------
    def ber_control(self, action, target_bits=1000000000, selftest=False):
        with self.lock:
            target_bits = clamp(int(target_bits), 0, (1 << 48) - 1)
            selftest = bool(selftest)
            if self.pl.simulate:
                if action == "start":
                    self.sim_ber = {
                        "running": True,
                        "done": False,
                        "selftest": selftest,
                        "target_bits": target_bits,
                        "start_t": time.time(),
                        "total_bits": 0,
                        "err_bits": 0,
                        "frames": 0,
                        "loss_cnt": 0,
                        "elapsed_ms": 0,
                    }
                    return True, f"Sim BER started (target={target_bits:,})"
                else:
                    self._update_sim_ber()
                    self.sim_ber["running"] = False
                    return True, "Sim BER stopped"

            if not self.has_telemetry():
                return False, "PL bitstream does not include v2.1 telemetry"

            if action == "start":
                self.pl.write32(REG_BER_TGT_LO_OFF, target_bits & 0xFFFFFFFF)
                self.pl.write32(REG_BER_TGT_HI_OFF, (target_bits >> 32) & 0xFFFF)
                ctrl_val = (1 << 0) | ((1 << 2) if selftest else 0)
                self.pl.write32(REG_BER_CTRL_OFF, ctrl_val)
                return True, f"BER test started (target={'continuous' if target_bits == 0 else f'{target_bits:,}'})"
            elif action == "stop":
                cur = self.pl.read32(REG_BER_CTRL_OFF)
                ctrl_val = (1 << 1) | (cur & (1 << 2))
                self.pl.write32(REG_BER_CTRL_OFF, ctrl_val)
                return True, "BER test stopped"
            return False, f"Unknown BER action '{action}'"

    def _update_sim_ber(self):
        sb = self.sim_ber
        if not sb["running"]:
            return
        dt = max(0.0, time.time() - sb["start_t"])
        # Real payload bit rate: 2 Msym/s * 2 bit/sym * 256/288 = 3,555,555 bps
        bits = int(dt * 3555555.0) & ~1
        if sb["target_bits"] > 0 and bits >= sb["target_bits"]:
            bits = sb["target_bits"]
            sb["running"] = False
            sb["done"] = True
        sb["total_bits"] = bits
        sb["frames"] = bits // 512
        sb["elapsed_ms"] = int(dt * 1000.0)
        sb["err_bits"] = 0

    def get_telemetry(self):
        with self.lock:
            if self.pl.simulate:
                self._update_sim_ber()
                sb = self.sim_ber
                total_bits = sb["total_bits"]
                err_bits = sb["err_bits"]
                tgt = sb["target_bits"]
                el_ms = sb["elapsed_ms"]
                rx_on = bool(self.cfg["rx_en"])
                adc_min = 185 if rx_on else 508
                adc_max = 865 if rx_on else 516
                adc_clip = 0
                freq_hz = 124.5 if rx_on else 0.0
                return self._format_telemetry(
                    supported=True,
                    signal_present=rx_on, timing_lock=rx_on, carrier_lock=rx_on,
                    rx_sync=rx_on, rx_lock=rx_on,
                    freq_offset_hz=freq_hz,
                    adc_min=adc_min, adc_max=adc_max, adc_clip=adc_clip,
                    ber_running=sb["running"], ber_done=sb["done"],
                    ber_selftest=sb["selftest"],
                    target_bits=tgt, total_bits=total_bits, err_bits=err_bits,
                    frames=sb["frames"], loss_cnt=sb["loss_cnt"], elapsed_ms=el_ms,
                )

            if not self.has_telemetry():
                return {"supported": False}

            rx_stat = self.pl.read32(REG_RX_STAT_OFF)
            obs_status = rx_stat & 0xFF
            rx_lock = bool((rx_stat >> 8) & 1)
            # Hardware m_sync is a 1-clock (10 ns) strobe per 144 us frame;
            # m_lock continuously qualifies sync_lock, so combine both for UI display.
            rx_sync = bool((rx_stat >> 9) & 1) or rx_lock
            ber_running = bool((rx_stat >> 10) & 1)
            ber_done = bool((rx_stat >> 11) & 1)

            signal_present = bool((obs_status >> 3) & 1)
            carrier_lock = bool((obs_status >> 6) & 1)
            timing_lock = bool((obs_status >> 7) & 1)

            freq_word = to_s32(self.pl.read32(REG_FREQ_WORD_OFF))
            freq_offset_hz = freq_word * SYM_RATE_HZ / 4294967296.0

            adc_stat = self.pl.read32(REG_ADC_STAT_OFF)
            adc_min = adc_stat & 0x3FF
            adc_max = (adc_stat >> 10) & 0x3FF
            adc_clip = (adc_stat >> 20) & 0xFFF

            ber_ctrl = self.pl.read32(REG_BER_CTRL_OFF)
            ber_selftest = bool((ber_ctrl >> 2) & 1)
            tgt_lo = self.pl.read32(REG_BER_TGT_LO_OFF)
            tgt_hi = self.pl.read32(REG_BER_TGT_HI_OFF) & 0xFFFF
            target_bits = (tgt_hi << 32) | tgt_lo

            # Atomic 48-bit read: LO read latches HI in hardware
            bits_lo = self.pl.read32(REG_BER_BITS_LO)
            bits_hi = self.pl.read32(REG_BER_BITS_HI) & 0xFFFF
            total_bits = (bits_hi << 32) | bits_lo
            err_bits = self.pl.read32(REG_BER_ERRS_OFF)
            frames = self.pl.read32(REG_BER_FRAMES_OFF)
            loss_cnt = self.pl.read32(REG_BER_LOSS_OFF) & 0xFFFF
            elapsed_ms = self.pl.read32(REG_BER_MS_OFF)

            return self._format_telemetry(
                supported=True,
                signal_present=signal_present, timing_lock=timing_lock,
                carrier_lock=carrier_lock, rx_sync=rx_sync, rx_lock=rx_lock,
                freq_offset_hz=freq_offset_hz,
                adc_min=adc_min, adc_max=adc_max, adc_clip=adc_clip,
                ber_running=ber_running, ber_done=ber_done, ber_selftest=ber_selftest,
                target_bits=target_bits, total_bits=total_bits, err_bits=err_bits,
                frames=frames, loss_cnt=loss_cnt, elapsed_ms=elapsed_ms,
            )

    def _format_telemetry(self, **kw):
        total_bits = kw["total_bits"]
        err_bits = kw["err_bits"]
        target_bits = kw["target_bits"]
        elapsed_ms = kw["elapsed_ms"]

        if total_bits == 0:
            ber_str = "--"
            ber_val = None
        elif err_bits == 0:
            ber_val = 0.0
            ber_str = f"< {1.0 / total_bits:.2e} (0 err)"
        else:
            ber_val = err_bits / total_bits
            ber_str = f"{ber_val:.3e}"

        rate_mbps = (total_bits / (elapsed_ms * 1000.0)) if elapsed_ms > 50 else 0.0
        progress_pct = 0.0
        eta_sec = None
        if target_bits > 0:
            progress_pct = min(100.0, total_bits * 100.0 / target_bits)
            if kw["ber_running"] and rate_mbps > 0.01:
                rem_bits = max(0, target_bits - total_bits)
                eta_sec = round(rem_bits / (rate_mbps * 1e6), 1)

        span = max(0, kw["adc_max"] - kw["adc_min"])
        adc_vpp = round(span / 1023.0 * ADC_FS_VPP_V, 3)

        return {
            "supported": kw["supported"],
            "rx": {
                "signal_present": kw["signal_present"],
                "timing_lock": kw["timing_lock"],
                "carrier_lock": kw["carrier_lock"],
                "rx_sync": kw["rx_sync"],
                "rx_lock": kw["rx_lock"],
                "freq_offset_hz": round(kw["freq_offset_hz"], 1),
                "freq_offset_khz": round(kw["freq_offset_hz"] / 1000.0, 3),
            },
            "adc": {
                "min": kw["adc_min"],
                "max": kw["adc_max"],
                "span": span,
                "vpp": adc_vpp,
                "clip": kw["adc_clip"],
            },
            "ber": {
                "running": kw["ber_running"],
                "done": kw["ber_done"],
                "selftest": kw["ber_selftest"],
                "target_bits": target_bits,
                "total_bits": total_bits,
                "err_bits": err_bits,
                "ber_val": ber_val,
                "ber_str": ber_str,
                "frames": kw["frames"],
                "loss_cnt": kw["loss_cnt"],
                "elapsed_ms": elapsed_ms,
                "rate_mbps": round(rate_mbps, 3),
                "progress_pct": round(progress_pct, 2),
                "eta_sec": eta_sec,
            },
        }

    # -----------------------------------------------------------------------
    # 8192x32-bit BRAM Snapshot Capture (ADC up to 16,384 pts / IQ up to 8,192 pts)
    # -----------------------------------------------------------------------
    def capture_snapshot(self, src="adc", count=4096):
        with self.lock:
            ts = time.strftime("%Y%m%d_%H%M%S")
            if src == "adc":
                count = clamp(int(count), 512, 16384)
                # Ensure even count (2 samples per 32-bit word)
                count = (count // 2) * 2
                words = count // 2
                src_code = 0
            elif src == "constellation":
                count = clamp(int(count), 256, 8192)
                words = count
                src_code = 1
            elif src == "timing":
                count = clamp(int(count), 256, 8192)
                words = count
                src_code = 2
            else:
                return False, f"Unknown capture src '{src}'", None

            if self.pl.simulate:
                if src == "adc":
                    freq_mhz = self.cfg["sine_phase_inc"] * FCLK_HZ / 16777216.0 / 1e6
                    if self.cfg["tx_mode"] == TX_MODE_PRBS:
                        freq_mhz = 7.0
                    amp_codes = 320.0 if self.cfg["tx_en"] else 3.0
                    samples = []
                    for i in range(count):
                        phase = 2.0 * math.pi * (freq_mhz * 1e6 / FCLK_HZ) * i
                        if self.cfg["tx_mode"] == TX_MODE_PRBS and self.cfg["tx_en"]:
                            sym_idx = i // 50
                            sym_ph = ((sym_idx * 37 + 11) % 4) * (math.pi / 2.0) + math.pi / 4.0
                            val = 512.0 + amp_codes * math.cos(phase + sym_ph) + random.gauss(0, 6.0)
                        else:
                            val = 512.0 + amp_codes * math.sin(phase) + random.gauss(0, 3.0)
                        samples.append(clamp(int(round(val)), 0, 1023))
                    metrics = compute_adc_metrics(samples)
                    res = {"src": "adc", "ts": ts, "fs_hz": FCLK_HZ, "samples": samples, "metrics": metrics}
                    self.last_adc_capture = res
                    return True, f"Simulated ADC capture ({count} pts)", res
                else:
                    pts_i, pts_q = [], []
                    sigma = 380.0 if src == "constellation" else 950.0
                    ref = 10000.0
                    for k in range(count):
                        if src == "timing":
                            ang = (k * 0.04) % (2.0 * math.pi)
                            r = ref * math.sqrt(2.0) + random.gauss(0, 450.0)
                            pts_i.append(int(round(r * math.cos(ang))))
                            pts_q.append(int(round(r * math.sin(ang))))
                        else:
                            si = ref if (k & 1) else -ref
                            sq = ref if ((k >> 1) & 1) else -ref
                            pts_i.append(int(round(si + random.gauss(0, sigma))))
                            pts_q.append(int(round(sq + random.gauss(0, sigma))))
                    metrics = compute_constellation_metrics(pts_i, pts_q)
                    res = {"src": src, "ts": ts, "i": pts_i, "q": pts_q, "metrics": metrics}
                    self.last_iq_capture = res
                    return True, f"Simulated {src} capture ({count} pts)", res

            if not self.has_telemetry():
                return False, "PL bitstream does not include v2.1 snapshot BRAM", None

            # Trigger BRAM snapshot capture
            ctrl_w = ((words & 0x3FFF) << 3) | ((src_code & 3) << 1) | 1
            self.pl.write32(REG_CAP_CTRL_OFF, ctrl_w)

            # Wait up to 400 ms for capture completion (ADC 16K takes 0.16ms; 8K IQ takes 4ms)
            t0 = time.time()
            done = False
            while time.time() - t0 < 0.4:
                st = self.pl.read32(REG_CAP_CTRL_OFF)
                if (st & 0x2) != 0:
                    done = True
                    break
                time.sleep(0.002)

            if not done:
                st = self.pl.read32(REG_CAP_CTRL_OFF)
                got = (st >> 16) & 0x3FFF
                return False, f"Capture timeout (got {got}/{words} words; is RX enabled & signal present?)", None

            # Reset BRAM read address and stream out words via auto-incrementing REG_CAP_DATA
            self.pl.write32(REG_CAP_ADDR_OFF, 0)
            raw_words = [self.pl.read32(REG_CAP_DATA_OFF) for _ in range(words)]

            if src == "adc":
                samples = []
                for w in raw_words:
                    samples.append(w & 0x3FF)
                    samples.append((w >> 16) & 0x3FF)
                metrics = compute_adc_metrics(samples)
                res = {"src": "adc", "ts": ts, "fs_hz": FCLK_HZ, "samples": samples, "metrics": metrics}
                self.last_adc_capture = res
                return True, f"Captured {len(samples)} ADC samples", res
            else:
                pts_i = [to_s16(w & 0xFFFF) for w in raw_words]
                pts_q = [to_s16((w >> 16) & 0xFFFF) for w in raw_words]
                metrics = compute_constellation_metrics(pts_i, pts_q)
                res = {"src": src, "ts": ts, "i": pts_i, "q": pts_q, "metrics": metrics}
                self.last_iq_capture = res
                return True, f"Captured {len(pts_i)} {src} I/Q points", res

    def build_export_csv(self, kind):
        with self.lock:
            buf = io.StringIO()
            ts = time.strftime("%Y%m%d_%H%M%S")
            if kind == "adc":
                cap = self.last_adc_capture
                if not cap:
                    return None, None
                m = cap["metrics"]
                buf.write(f"# Ez_QPSK Raw ADC Waveform Export ({cap['ts']})\n")
                buf.write(f"# fs_hz={cap['fs_hz']}, count={m['count']}, min={m['min']}, max={m['max']}, vpp={m['vpp']}V, clip={m['clip']}\n")
                buf.write("index,time_us,adc_code,voltage_v\n")
                for idx, code in enumerate(cap["samples"]):
                    v = (code - 511.5) / 1023.0 * ADC_FS_VPP_V
                    buf.write(f"{idx},{idx * 0.01:.4f},{code},{v:.5f}\n")
                return f"ezqpsk_adc_{m['count']}pts_{cap['ts']}.csv", buf.getvalue()

            if kind == "constellation":
                cap = self.last_iq_capture
                if not cap:
                    return None, None
                m = cap["metrics"]
                buf.write(f"# Ez_QPSK {cap['src']} I/Q Export ({cap['ts']})\n")
                buf.write(f"# count={m['count']}, evm_pct={m['evm_pct']}, snr_db={m['snr_db']}, dc_i={m['dc_i']}, dc_q={m['dc_q']}\n")
                buf.write("index,I,Q,magnitude,phase_deg\n")
                for idx, (iv, qv) in enumerate(zip(cap["i"], cap["q"])):
                    mag = math.hypot(iv, qv)
                    ph = math.degrees(math.atan2(qv, iv))
                    buf.write(f"{idx},{iv},{qv},{mag:.2f},{ph:.2f}\n")
                return f"ezqpsk_{cap['src']}_{m['count']}pts_{cap['ts']}.csv", buf.getvalue()

            if kind == "ber":
                tel = self.get_telemetry()
                st = self.get_status()
                buf.write(f"# Ez_QPSK BER & Link Report ({ts})\n")
                buf.write("key,value\n")
                rows = [
                    ("timestamp", ts),
                    ("slot", f"{st['cur_slot']} ({st['slot_name']})"),
                    ("mode", st["mode_name"]),
                    ("tx_en", st["cfg"]["tx_en"]),
                    ("rx_en", st["cfg"]["rx_en"]),
                    ("tx_gain_q8", st["cfg"]["tx_gain_q8"]),
                    ("qpsk_vrms_est", st["calc"]["qpsk_vrms"]),
                ]
                if tel.get("supported"):
                    b = tel["ber"]
                    r = tel["rx"]
                    a = tel["adc"]
                    rows += [
                        ("ber_selftest", b["selftest"]),
                        ("ber_running", b["running"]),
                        ("ber_done", b["done"]),
                        ("target_bits", b["target_bits"]),
                        ("total_bits", b["total_bits"]),
                        ("error_bits", b["err_bits"]),
                        ("ber_summary", b["ber_str"]),
                        ("frames", b["frames"]),
                        ("lock_loss_cnt", b["loss_cnt"]),
                        ("elapsed_ms", b["elapsed_ms"]),
                        ("rate_mbps", b["rate_mbps"]),
                        ("rx_lock", r["rx_lock"]),
                        ("freq_offset_khz", r["freq_offset_khz"]),
                        ("adc_min", a["min"]),
                        ("adc_max", a["max"]),
                        ("adc_vpp", a["vpp"]),
                        ("adc_clip", a["clip"]),
                    ]
                for k, v in rows:
                    buf.write(f"{k},{v}\n")
                return f"ezqpsk_ber_report_{ts}.csv", buf.getvalue()
            return None, None

    def get_status(self):
        with self.lock:
            r0 = self.pl.read32(REG_CTRL0_OFF)
            r1 = self.pl.read32(REG_AMP_OFF)
            r2 = self.pl.read32(REG_FREQ_OFF)
            r3 = self.pl.read32(REG_DC_OFF)
            online, magic = self.pl_online()

            c = self.cfg
            qpsk_vrms = c["tx_gain_q8"] * QPSK_REF_VRMS_MV / QPSK_REF_GAIN_Q8 / 1000.0
            sine_vpp = c["sine_amp"] * 2.0 * DAC_FS_VPP_MV / 4095.0 / 1000.0
            sine_vrms = sine_vpp / (2.0 * math.sqrt(2.0))
            freq_mhz = c["sine_phase_inc"] * FCLK_HZ / 16777216.0 / 1e6
            dc_v = (c["dc_code"] - 2048) * (DAC_FS_VPP_MV / 2.0) / 2047.5 / 1000.0

            return {
                "pl_online": online,
                "pl_magic": f"0x{magic:04X}",
                "telemetry_v2": self.has_telemetry(),
                "simulated": self.pl.simulate,
                "cur_slot": self.cur_slot,
                "slot_name": PRESETS[self.cur_slot - 1]["name"],
                "custom_override": self.custom_override,
                "dirty": self.dirty,
                "last_saved_ts": self.last_saved_ts,
                "last_save_msg": self.last_save_msg,
                "mode_name": MODE_NAMES.get(c["tx_mode"], "IDLE (0V)"),
                "cfg": dict(c),
                "calc": {
                    "qpsk_vrms": round(qpsk_vrms, 3),
                    "sine_vpp": round(sine_vpp, 3),
                    "sine_vrms": round(sine_vrms, 3),
                    "freq_mhz": round(freq_mhz, 4),
                    "dc_v": round(dc_v, 3),
                },
                "regs": {
                    "R0": f"0x{r0:08X}",
                    "R1": f"0x{r1:08X}",
                    "R2": f"0x{r2:08X}",
                    "R3": f"0x{r3:08X}",
                },
                "presets": [{"slot_id": p["slot_id"], "name": p["name"]} for p in PRESETS],
            }


def get_system_info():
    info = {
        "hostname": socket.gethostname(),
        "kernel": run_cmd(["uname", "-a"])[1],
        "uptime": "",
        "mem": "",
        "ip_addr": run_cmd(["ip", "-br", "addr"])[1],
        "usb": run_cmd(["lsusb"])[1],
        "wlan": "",
        "wifi_log": "",
        "dmesg_usb_net": "",
    }
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as f:
            sec = int(float(f.read().split()[0]))
            h, rem = divmod(sec, 3600)
            m, s = divmod(rem, 60)
            info["uptime"] = f"{h}h {m}m {s}s"
    except Exception:
        pass
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            lines = [f.readline().strip() for _ in range(3)]
            info["mem"] = " | ".join(lines)
    except Exception:
        pass
    rc_iw, out_iw = run_cmd(["iw", "dev"])
    info["wlan"] = out_iw if rc_iw == 0 and out_iw else "(No wireless interface detected yet)"
    try:
        if os.path.isfile("/tmp/wifi_ap.log"):
            with open("/tmp/wifi_ap.log", "r", encoding="utf-8", errors="replace") as f:
                info["wifi_log"] = f.read()[-2000:]
    except Exception:
        pass
    rc_dm, out_dm = run_cmd(["sh", "-c", "dmesg | grep -iE 'usb|wlan|wifi|rtl|mt76|rt28|ath|phy|eth0|macb' | tail -n 30"])
    if rc_dm == 0:
        info["dmesg_usb_net"] = out_dm
    return info


def get_iface_ipv4(iface):
    rc, out = run_cmd(["ip", "-4", "-o", "addr", "show", "dev", iface], timeout=2)
    if rc != 0 or not out:
        return None
    for part in out.split():
        if "/" in part and part[0].isdigit():
            return part.split("/")[0]
    return None


def _mdns_encode_name(name):
    out = b""
    for lbl in name.strip(".").split("."):
        b = lbl.encode("ascii")
        out += bytes([len(b)]) + b
    return out + b"\x00"


def _mdns_build_response(hostname, ip_str):
    qname = _mdns_encode_name(hostname)
    ip_bytes = socket.inet_aton(ip_str)
    # Header: ID=0, Flags=0x8400 (response + authoritative), QD=0, AN=1, NS=0, AR=0
    hdr = struct.pack("!HHHHHH", 0, 0x8400, 0, 1, 0, 0)
    # Answer: name, TYPE=A(1), CLASS=IN|cache-flush(0x8001), TTL=120, RDLEN=4, RDATA
    ans = qname + struct.pack("!HHIH", 1, 0x8001, 120, 4) + ip_bytes
    return hdr + ans


def _mdns_parse_qname(pkt, off):
    labels = []
    seen = set()
    end_off = None
    while off < len(pkt):
        if off in seen:
            break
        seen.add(off)
        ln = pkt[off]
        if ln == 0:
            if end_off is None:
                end_off = off + 1
            break
        if (ln & 0xC0) == 0xC0:
            if off + 1 >= len(pkt):
                break
            if end_off is None:
                end_off = off + 2
            off = ((ln & 0x3F) << 8) | pkt[off + 1]
            continue
        off += 1
        if off + ln > len(pkt):
            break
        labels.append(pkt[off:off + ln].decode("ascii", errors="ignore"))
        off += ln
    return ".".join(labels).lower(), (end_off if end_off is not None else off)


def mdns_worker(stop_evt, hostname="ezqpsk.local"):
    """Zero-dependency mDNS responder so phones/PCs can open http://ezqpsk.local."""
    mcast_grp = "224.0.0.251"
    mcast_port = 5353
    sock = None
    joined_ips = set()
    last_ip = None
    last_check = 0.0

    while not stop_evt.is_set():
        now = time.time()
        if sock is None:
            try:
                sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if hasattr(socket, "SO_REUSEPORT"):
                    try:
                        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                    except OSError:
                        pass
                sock.bind(("", mcast_port))
                sock.settimeout(1.0)
                sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
            except Exception:
                if sock is not None:
                    try:
                        sock.close()
                    except Exception:
                        pass
                    sock = None
                time.sleep(2.0)
                continue

        if now - last_check >= 3.0:
            last_check = now
            wlan_ip = get_iface_ipv4("wlan0")
            eth_ip = get_iface_ipv4("eth0")
            cur_ip = wlan_ip or eth_ip
            for ip in (wlan_ip, eth_ip):
                if ip and ip not in joined_ips:
                    try:
                        mreq = socket.inet_aton(mcast_grp) + socket.inet_aton(ip)
                        sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
                        joined_ips.add(ip)
                    except OSError:
                        pass
            if cur_ip and cur_ip != last_ip:
                last_ip = cur_ip
                try:
                    sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(cur_ip))
                    pkt = _mdns_build_response(hostname, cur_ip)
                    sock.sendto(pkt, (mcast_grp, mcast_port))
                except OSError:
                    pass

        try:
            data, addr = sock.recvfrom(2048)
        except socket.timeout:
            continue
        except Exception:
            continue

        if len(data) < 12:
            continue
        flags = struct.unpack_from("!H", data, 2)[0]
        if (flags & 0x8000) != 0:
            continue  # ignore responses
        qdcount = struct.unpack_from("!H", data, 4)[0]
        off = 12
        matched = False
        for _ in range(min(qdcount, 16)):
            qname, off = _mdns_parse_qname(data, off)
            if off + 4 > len(data):
                break
            qtype, _qclass = struct.unpack_from("!HH", data, off)
            off += 4
            if qname == hostname and qtype in (1, 255):
                matched = True
                break
        if matched and last_ip:
            try:
                resp = _mdns_build_response(hostname, last_ip)
                sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(last_ip))
                sock.sendto(resp, (mcast_grp, mcast_port))
                if addr and addr[1] != mcast_port:
                    sock.sendto(resp, addr)
            except OSError:
                pass

    if sock is not None:
        try:
            sock.close()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Cloudflare DDNS Manager (zero-dependency via static /tmp/cf_ddns helper)
# ---------------------------------------------------------------------------
DDNS_CFG_FILENAME = "cf_ddns.json"
DDNS_BIN_SD_NAME  = "cf_ddns"
DDNS_BIN_TMP      = "/tmp/cf_ddns"


def sync_clock_if_needed():
    """Sync Linux clock via NTP or HTTP Date header if RTC is still in 1970 (needed for HTTPS TLS)."""
    if time.time() > 1700000000:
        return True, "clock already valid"

    epoch = None
    # 1. Try lightweight SNTP (UDP port 123)
    for host in ("ntp.aliyun.com", "time.cloudflare.com", "pool.ntp.org"):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(2.5)
            pkt = b"\x1b" + 47 * b"\x00"
            s.sendto(pkt, (host, 123))
            resp, _ = s.recvfrom(1024)
            s.close()
            if len(resp) >= 48:
                sec = struct.unpack("!I", resp[40:44])[0]
                if sec > 2208988800 + 1700000000:
                    epoch = sec - 2208988800
                    break
        except Exception:
            pass

    # 2. Fallback: plain HTTP Date header (works even if UDP/123 is blocked)
    if epoch is None:
        for host in ("1.1.1.1", "api.cloudflare.com", "www.baidu.com"):
            try:
                s = socket.create_connection((host, 80), timeout=3.0)
                s.sendall(f"HEAD / HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n".encode("ascii"))
                raw = s.recv(1024).decode("iso-8859-1", errors="ignore")
                s.close()
                for line in raw.splitlines():
                    if line.lower().startswith("date:"):
                        dt = email.utils.parsedate_to_datetime(line.split(":", 1)[1].strip())
                        ep = int(dt.timestamp())
                        if ep > 1700000000:
                            epoch = ep
                            break
                if epoch is not None:
                    break
            except Exception:
                pass

    if epoch is None:
        return False, "网络校时失败（NTP 与 HTTP 均超时）"

    # Set system clock via BusyBox date -u -s "YYYY-MM-DD HH:MM:SS"
    tm = time.gmtime(epoch)
    tstr = time.strftime("%Y-%m-%d %H:%M:%S", tm)
    rc, out = run_cmd(["date", "-u", "-s", tstr], timeout=3)
    if rc != 0:
        rc, out = run_cmd(["date", "-u", "-s", f"@{epoch}"], timeout=3)
    if rc == 0:
        return True, f"UTC synced to {tstr}"
    return False, f"date set failed: {out}"


class DdnsManager:
    def __init__(self, ctrl):
        self.ctrl = ctrl
        self.lock = threading.RLock()
        self.cfg = {
            "enabled": False,
            "record": "",
            "api_token": "",
            "zone_id": "",
            "ttl": 60,
        }
        self.status = {
            "bin_ready": False,
            "ok": None,
            "action": "",
            "ip": "",
            "record": "",
            "msg": "未配置",
            "updated_at": "",
        }
        self.last_pushed_ip = None
        self.last_attempt_ts = 0.0
        self._load_from_sd()

    def _load_from_sd(self):
        with self.lock:
            if self.ctrl.pl.simulate:
                self.status["bin_ready"] = True
                self.status["msg"] = "模拟模式 (DDNS 就绪)"
                return
            ok, _ = self.ctrl._mount_sd(rw=False)
            if ok:
                try:
                    bin_src = os.path.join(SD_MNT, DDNS_BIN_SD_NAME)
                    if os.path.isfile(bin_src):
                        with open(bin_src, "rb") as sf, open(DDNS_BIN_TMP, "wb") as df:
                            df.write(sf.read())
                        os.chmod(DDNS_BIN_TMP, 0o755)
                        self.status["bin_ready"] = True
                    cfg_src = os.path.join(SD_MNT, DDNS_CFG_FILENAME)
                    if os.path.isfile(cfg_src):
                        with open(cfg_src, "r", encoding="utf-8") as f:
                            raw = json.load(f)
                        self.cfg["enabled"] = bool(raw.get("enabled", False))
                        self.cfg["record"] = str(raw.get("record", "")).strip()
                        self.cfg["api_token"] = str(raw.get("api_token", "")).strip()
                        self.cfg["zone_id"] = str(raw.get("zone_id", "")).strip()
                        self.cfg["ttl"] = int(raw.get("ttl", 60))
                        self.status["record"] = self.cfg["record"]
                        self.status["msg"] = "已从 SD 卡加载配置，等待联网刷新" if self.cfg["enabled"] else "已加载配置（未启用）"
                except Exception as exc:
                    self.status["msg"] = f"加载 DDNS 配置失败: {exc}"
                finally:
                    self.ctrl._umount_sd()
            if os.path.isfile(DDNS_BIN_TMP):
                self.status["bin_ready"] = True

    def save_config(self, body):
        with self.lock:
            self.cfg["enabled"] = bool(body.get("enabled", self.cfg["enabled"]))
            if "record" in body:
                self.cfg["record"] = str(body.get("record", "")).strip()
            tok_in = str(body.get("api_token", "")).strip()
            if tok_in:
                self.cfg["api_token"] = tok_in
            if "zone_id" in body:
                self.cfg["zone_id"] = str(body.get("zone_id", "")).strip()
            if "ttl" in body:
                try:
                    self.cfg["ttl"] = clamp(int(body.get("ttl", 60)), 1, 86400)
                except Exception:
                    self.cfg["ttl"] = 60
            self.last_pushed_ip = None

            if self.ctrl.pl.simulate:
                self.status["record"] = self.cfg["record"]
                return True, "Simulated save OK"

            ok, msg = self.ctrl._mount_sd(rw=True)
            if not ok:
                return False, f"SD 挂载失败: {msg}"
            try:
                tmp_path = os.path.join(SD_MNT, DDNS_CFG_FILENAME + ".tmp")
                dst_path = os.path.join(SD_MNT, DDNS_CFG_FILENAME)
                with open(tmp_path, "w", encoding="utf-8") as f:
                    json.dump(self.cfg, f, indent=2, ensure_ascii=False)
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(tmp_path, dst_path)
                os.sync()
                return True, "DDNS 配置已安全保存到 SD 卡"
            except Exception as exc:
                return False, f"写入 SD 失败: {exc}"
            finally:
                self.ctrl._umount_sd()

    def get_active_ip(self):
        if self.ctrl.pl.simulate:
            return "192.168.43.140"
        return get_iface_ipv4("wlan0") or get_iface_ipv4("eth0") or ""

    def update_now(self, force=False):
        with self.lock:
            cur_ip = self.get_active_ip()
            if not self.cfg["enabled"] and not force:
                return False, "DDNS 未启用"
            if not self.cfg["record"] or not self.cfg["api_token"]:
                self.status["ok"] = False
                self.status["msg"] = "请先填写域名和 Cloudflare API Token"
                return False, self.status["msg"]
            if not cur_ip:
                self.status["msg"] = "等待 Wi-Fi / 有线获取 IP..."
                return False, self.status["msg"]
            if not force and cur_ip == self.last_pushed_ip:
                return True, f"IP 未变化 ({cur_ip})"
            if self.ctrl.pl.simulate:
                ts = time.strftime("%H:%M:%S", time.gmtime(time.time() + 8 * 3600))
                self.last_pushed_ip = cur_ip
                self.status.update({
                    "ok": True, "action": "updated", "ip": cur_ip,
                    "record": self.cfg["record"],
                    "msg": f"[Sim] Updated {self.cfg['record']} -> {cur_ip}",
                    "updated_at": ts,
                })
                return True, self.status["msg"]
            if not os.path.isfile(DDNS_BIN_TMP):
                self._load_from_sd()
            if not os.path.isfile(DDNS_BIN_TMP):
                self.status["ok"] = False
                self.status["msg"] = "SD 卡缺少 cf_ddns 可执行文件"
                return False, self.status["msg"]

            # Ensure board clock is valid (not 1970) before strict HTTPS TLS verification
            clk_ok, clk_msg = sync_clock_if_needed()
            if not clk_ok:
                self.status["ok"] = False
                self.status["msg"] = clk_msg
                return False, clk_msg

            cmd = [
                DDNS_BIN_TMP,
                "-token", self.cfg["api_token"],
                "-record", self.cfg["record"],
                "-ip", cur_ip,
                "-ttl", str(self.cfg["ttl"]),
                "-proxied=false",
            ]
            if self.cfg["zone_id"]:
                cmd += ["-zone", self.cfg["zone_id"]]
            self.last_attempt_ts = time.time()
            rc, out = run_cmd(cmd, timeout=20)
            ts = time.strftime("%H:%M:%S", time.gmtime(time.time() + 8 * 3600))
            try:
                res = json.loads(out.splitlines()[-1]) if out else {}
            except Exception:
                res = {"ok": False, "msg": out or f"exit {rc}"}
            ok = bool(res.get("ok")) and rc == 0
            if ok:
                self.last_pushed_ip = cur_ip
                if res.get("zone_id") and not self.cfg["zone_id"]:
                    self.cfg["zone_id"] = res["zone_id"]
            self.status.update({
                "ok": ok,
                "action": res.get("action", ""),
                "ip": cur_ip,
                "record": self.cfg["record"],
                "msg": res.get("msg", out or f"rc={rc}"),
                "updated_at": ts,
            })
            return ok, self.status["msg"]

    def get_public_state(self):
        with self.lock:
            tok = self.cfg["api_token"]
            hint = ("..." + tok[-4:]) if len(tok) >= 4 else ("已保存" if tok else "")
            return {
                "enabled": self.cfg["enabled"],
                "record": self.cfg["record"],
                "zone_id": self.cfg["zone_id"],
                "ttl": self.cfg["ttl"],
                "has_token": bool(tok),
                "token_hint": hint,
                "current_ip": self.get_active_ip(),
                "status": dict(self.status),
            }


def ddns_worker(ddns_mgr, stop_evt):
    """Automatically refresh Cloudflare DDNS whenever Wi-Fi IP appears or changes."""
    while not stop_evt.is_set():
        try:
            st = ddns_mgr.get_public_state()
            cur_ip = st["current_ip"]
            if st["enabled"] and st["has_token"] and st["record"] and cur_ip:
                need_push = (cur_ip != ddns_mgr.last_pushed_ip)
                retry_cool = (time.time() - ddns_mgr.last_attempt_ts) >= 30.0
                if need_push and retry_cool:
                    ddns_mgr.update_now(force=False)
        except Exception:
            pass
        for _ in range(5):
            if stop_evt.is_set():
                break
            time.sleep(1.0)


def gpio_worker(ctrl, stop_evt):
    tick = 0
    blink_phase = True
    k1_cnt = k2_cnt = 0
    k1_latched = k2_latched = False
    while not stop_evt.is_set():
        k1, k2 = ctrl.read_keys()
        direction = 0
        if k1:
            if k1_cnt < 3:
                k1_cnt += 1
            if k1_cnt == 3 and not k1_latched:
                k1_latched = True
                direction = +1
        else:
            k1_cnt = 0
            k1_latched = False
        if k2:
            if k2_cnt < 3:
                k2_cnt += 1
            if k2_cnt == 3 and not k2_latched:
                k2_latched = True
                direction = -1
        else:
            k2_cnt = 0
            k2_latched = False

        if direction != 0:
            nxt = ctrl.cur_slot + direction
            if nxt > len(PRESETS):
                nxt = 1
            elif nxt < 1:
                nxt = len(PRESETS)
            ctrl.load_slot(nxt, mark_dirty=True)
            blink_phase = True
            tick = 0

        if (tick % 30) == 0:
            blink_phase = not blink_phase

        slot = ctrl.cur_slot
        hi, lo = slot // 3, slot % 3
        l1 = True if hi == 2 else (blink_phase if hi == 1 else False)
        l2 = True if lo == 2 else (blink_phase if lo == 1 else False)
        ctrl.set_leds(l1, l2)
        tick += 1
        time.sleep(0.01)


# ---------------------------------------------------------------------------
# Embedded Mobile-First Pocket Instrument UI (zero external dependencies)
# ---------------------------------------------------------------------------
INDEX_HTML = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<title>Ez_QPSK 信号源与测试仪</title>
<style>
:root{--bg:#0f172a;--card:#1e293b;--card2:#263348;--fg:#f1f5f9;--muted:#94a3b8;--pri:#38bdf8;--ok:#22c55e;--warn:#f59e0b;--err:#ef4444;--bdr:#334155;}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent;}
body{margin:0;padding:12px;background:var(--bg);color:var(--fg);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;max-width:740px;margin:0 auto;}
h1{font-size:18px;margin:0 0 8px 0;display:flex;align-items:center;justify-content:space-between;gap:8px;}
h2{font-size:14px;margin:0 0 8px 0;color:#e2e8f0;display:flex;justify-content:space-between;align-items:center;}
.badge{font-size:12px;padding:3px 8px;border-radius:99px;font-weight:600;background:var(--card2);color:var(--muted);}
.badge.ok{background:#14532d;color:#86efac;}.badge.warn{background:#78350f;color:#fde68a;}.badge.err{background:#7f1d1d;color:#fca5a5;}
.card{background:var(--card);border:1px solid var(--bdr);border-radius:12px;padding:12px;margin-bottom:10px;}
.summary{display:grid;grid-template-columns:1fr 1fr;gap:8px;font-size:13px;}
.kv{background:var(--card2);padding:8px 10px;border-radius:8px;}
.kv .k{font-size:11px;color:var(--muted);margin-bottom:2px;}.kv .v{font-size:15px;font-weight:700;color:var(--fg);}
.savebar{display:flex;gap:8px;margin-top:10px;align-items:center;flex-wrap:wrap;}
button{border:none;border-radius:8px;padding:9px 11px;font-size:13px;font-weight:600;cursor:pointer;background:var(--card2);color:var(--fg);transition:transform .05s;}
button:active{transform:scale(0.97);}
button.pri{background:var(--pri);color:#0f172a;}
button.ok{background:var(--ok);color:#052e16;}
button.warn{background:var(--warn);color:#451a03;}
button.err{background:var(--err);color:#fff;}
button.active{outline:2px solid var(--pri);background:#0c4a6e;color:#e0f2fe;}
.tabs{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;margin-bottom:10px;}
.tabs button{padding:9px 2px;font-size:12px;}
.grid2{display:grid;grid-template-columns:1fr 1fr;gap:8px;}
.grid3{display:grid;grid-template-columns:repeat(3,1fr);gap:6px;}
.grid4{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;}
.row{display:flex;gap:8px;align-items:center;margin-top:8px;flex-wrap:wrap;}
.label{font-size:13px;color:var(--muted);margin-top:10px;display:flex;justify-content:space-between;align-items:center;}
input[type=range]{width:100%;height:28px;accent-color:var(--pri);}
input[type=number],input[type=text],select{background:#0b1220;border:1px solid var(--bdr);color:var(--fg);border-radius:8px;padding:7px 9px;font-size:13px;}
input[type=number]{width:105px;}
.chips{display:flex;gap:6px;flex-wrap:wrap;margin-top:6px;}
.chips button{padding:6px 9px;font-size:12px;}
.toggles{display:grid;grid-template-columns:repeat(4,1fr);gap:6px;margin-top:8px;}
.toggles button{padding:9px 4px;font-size:12px;}
.toggles button.on{background:#15803d;color:#dcfce7;}
.leds{display:flex;gap:6px;flex-wrap:wrap;margin-bottom:8px;}
.led{font-size:11px;padding:4px 8px;border-radius:99px;background:#1e293b;border:1px solid var(--bdr);color:var(--muted);}
.led.on{background:#14532d;border-color:#22c55e;color:#86efac;}
.led.bad{background:#7f1d1d;border-color:#ef4444;color:#fca5a5;}
.progwrap{width:100%;height:10px;background:#0b1220;border-radius:99px;overflow:hidden;border:1px solid var(--bdr);margin-top:8px;}
.progbar{height:100%;background:linear-gradient(90deg,#0ea5e9,#22c55e);width:0%;transition:width .3s;}
canvas{width:100%;background:#08101e;border:1px solid var(--bdr);border-radius:8px;display:block;margin-top:8px;}
pre{background:#0b1220;border:1px solid var(--bdr);border-radius:8px;padding:8px;font-size:11px;overflow-x:auto;white-space:pre-wrap;word-break:break-all;margin:6px 0 0 0;color:#cbd5e1;max-height:220px;}
.hidden{display:none;}
.toast{position:fixed;bottom:16px;left:50%;transform:translateX(-50%);background:#0284c7;color:#fff;padding:8px 16px;border-radius:99px;font-size:13px;font-weight:600;box-shadow:0 6px 20px rgba(0,0,0,.45);opacity:0;pointer-events:none;transition:opacity .2s;z-index:99;}
.toast.show{opacity:1;}
.mono{font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:12px;color:var(--muted);}
</style>
</head>
<body>
<h1>
  <span>Ez_QPSK 信号源与测试仪</span>
  <span id="plBadge" class="badge">连接中...</span>
</h1>

<div class="card">
  <div class="summary">
    <div class="kv"><div class="k">当前模式 / 槽位</div><div class="v" id="sumMode">--</div></div>
    <div class="kv"><div class="k">主输出指标</div><div class="v" id="sumMetric">--</div></div>
  </div>
  <div class="savebar">
    <button class="ok" style="flex:1" onclick="saveState()">💾 保存为开机默认</button>
    <button onclick="refreshAll()">🔄 刷新</button>
    <span id="dirtyBadge" class="badge">已同步</span>
  </div>
  <div class="mono" id="saveHint" style="margin-top:6px;"></div>
</div>

<div class="tabs">
  <button id="tabBtn0" class="active" onclick="showTab(0)">快捷槽位</button>
  <button id="tabBtn1" onclick="showTab(1)">自由调参</button>
  <button id="tabBtn2" onclick="showTab(2)">📊 数据/测试</button>
  <button id="tabBtn3" onclick="showTab(3)">系统/网卡</button>
</div>

<!-- Tab 0: Presets -->
<div id="tab0" class="card">
  <div class="grid2" id="presetGrid"></div>
</div>

<!-- Tab 1: Free Tuning -->
<div id="tab1" class="hidden">
  <div class="card">
    <div class="label" style="margin-top:0"><span>信号模式</span><span class="mono" id="regSummary"></span></div>
    <div class="grid4" style="margin-top:6px;">
      <button id="mPrbs" onclick="sendCmd('mode prbs')">QPSK</button>
      <button id="mSine" onclick="sendCmd('mode sine')">正弦 CW</button>
      <button id="mDc"   onclick="sendCmd('mode dc')">直流 DC</button>
      <button id="mOff"  onclick="sendCmd('mode off')">关闭 0V</button>
    </div>
    <div class="toggles">
      <button id="tTx"   onclick="toggleBit('tx')">TX</button>
      <button id="tRx"   onclick="toggleBit('rx')">RX</button>
      <button id="tBer"  onclick="toggleBit('ber')">BER</button>
      <button id="tSelf" onclick="toggleBit('self')">自检</button>
    </div>
  </div>

  <div class="card">
    <div class="label" style="margin-top:0"><span>QPSK 发射增益 (tx_gain_q8)</span><strong id="qpskValLbl">--</strong></div>
    <input type="range" id="gainSlider" min="0" max="2500" step="1" oninput="gid('gainInput').value=this.value" onchange="sendCmd('gain '+this.value)">
    <div class="row">
      <input type="number" id="gainInput" min="0" max="4095" step="1">
      <button class="pri" onclick="sendCmd('gain '+gid('gainInput').value)">设 Gain</button>
      <input type="number" id="qpskVrmsInput" min="0" max="12" step="0.1" style="width:84px">
      <button onclick="sendCmd('vrms '+gid('qpskVrmsInput').value)">设 Vrms</button>
    </div>
    <div class="chips">
      <button onclick="sendCmd('gain 328')">1V (328)</button>
      <button onclick="sendCmd('gain 655')">2V (655)</button>
      <button onclick="sendCmd('gain 983')">3V (983)</button>
      <button onclick="sendCmd('gain 1024')">1024 (V2推荐)</button>
      <button onclick="sendCmd('gain 1536')">4.69V (1536)</button>
    </div>
  </div>

  <div class="card">
    <div class="label" style="margin-top:0"><span>正弦频率 (MHz)</span><strong id="freqValLbl">--</strong></div>
    <input type="range" id="freqSlider" min="0.1" max="20" step="0.1" oninput="gid('freqInput').value=this.value" onchange="sendCmd('freq '+this.value)">
    <div class="row">
      <input type="number" id="freqInput" min="0.001" max="45" step="0.1">
      <button class="pri" onclick="sendCmd('freq '+gid('freqInput').value)">设频率</button>
      <button onclick="stepFreq(-0.5)">-0.5</button>
      <button onclick="stepFreq(+0.5)">+0.5</button>
    </div>
    <div class="chips">
      <button onclick="sendCmd('freq 0.5')">0.5M</button>
      <button onclick="sendCmd('freq 1.0')">1M</button>
      <button onclick="sendCmd('freq 2.0')">2M</button>
      <button onclick="sendCmd('freq 3.0')">3M</button>
      <button onclick="sendCmd('freq 5.0')">5M</button>
      <button onclick="sendCmd('freq 7.0')">7M</button>
      <button onclick="sendCmd('freq 10.0')">10M</button>
      <button onclick="sendCmd('freq 14.0')">14M</button>
    </div>

    <div class="label"><span>正弦幅值 (amp 0..2047 / Vpp)</span><strong id="ampValLbl">--</strong></div>
    <input type="range" id="ampSlider" min="0" max="2047" step="1" oninput="gid('ampInput').value=this.value" onchange="sendCmd('amp '+this.value)">
    <div class="row">
      <input type="number" id="ampInput" min="0" max="2047" step="1">
      <button class="pri" onclick="sendCmd('amp '+gid('ampInput').value)">设 Amp</button>
      <input type="number" id="vppInput" min="0" max="22" step="0.5" style="width:84px">
      <button onclick="sendCmd('vpp '+gid('vppInput').value)">设 Vpp</button>
    </div>
    <div class="chips">
      <button onclick="sendCmd('amp 256')">256</button>
      <button onclick="sendCmd('amp 512')">512</button>
      <button onclick="sendCmd('amp 1024')">1024</button>
      <button onclick="sendCmd('amp 1247')">1247 (~13.4Vpp)</button>
      <button onclick="sendCmd('amp 1536')">1536</button>
      <button onclick="sendCmd('amp 2047')">2047 (满幅)</button>
    </div>
  </div>

  <div class="card">
    <div class="label" style="margin-top:0"><span>直流偏置 (code 0..4095 / -11..+11V)</span><strong id="dcValLbl">--</strong></div>
    <input type="range" id="dcSlider" min="0" max="4095" step="1" oninput="gid('dcInput').value=this.value" onchange="sendCmd('dc '+this.value)">
    <div class="row">
      <input type="number" id="dcInput" min="0" max="4095" step="1">
      <button class="pri" onclick="sendCmd('dc '+gid('dcInput').value)">设 Code</button>
      <input type="number" id="dcvInput" min="-11" max="11" step="0.5" style="width:84px">
      <button onclick="sendCmd('dcv '+gid('dcvInput').value)">设电压(V)</button>
    </div>
    <div class="chips">
      <button onclick="sendCmd('dc 0')">0 (-11V)</button>
      <button onclick="sendCmd('dc 2048')">2048 (0V)</button>
      <button onclick="sendCmd('dc 4095')">4095 (+11V)</button>
    </div>
  </div>
</div>

<!-- Tab 2: Live Data, 1e-9 BER Test, Constellation, 16K ADC Waveform & FFT -->
<div id="tab2" class="hidden">
  <!-- Live RX Status -->
  <div class="card">
    <h2><span>实时接收链路状态</span><span class="mono" id="rxFreqLbl">频偏: -- kHz</span></h2>
    <div class="leds">
      <span id="ledSig" class="led">信号检测</span>
      <span id="ledTim" class="led">定时锁</span>
      <span id="ledCar" class="led">载波锁</span>
      <span id="ledSyn" class="led">帧同步</span>
      <span id="ledAll" class="led">总锁定</span>
      <span id="ledClip" class="led">ADC 正常</span>
    </div>
    <div class="grid3">
      <div class="kv"><div class="k">ADC 峰峰值</div><div class="v" id="adcVppLbl">--</div></div>
      <div class="kv"><div class="k">ADC 码值范围</div><div class="v" id="adcSpanLbl">--</div></div>
      <div class="kv"><div class="k">10ms 削顶点数</div><div class="v" id="adcClipLbl">--</div></div>
    </div>
  </div>

  <!-- Hardware 1e-9 BER Test -->
  <div class="card">
    <h2><span>硬件误码测试 (1e-9 级 PRBS7)</span><span id="berStateBadge" class="badge">空闲</span></h2>
    <div class="row" style="margin-top:0">
      <select id="berTargetSel">
        <option value="1000000">1e6 bits (~0.3s)</option>
        <option value="10000000">1e7 bits (~2.8s)</option>
        <option value="100000000">1e8 bits (~28s)</option>
        <option value="1000000000" selected>1e9 bits (~4.7min · 1e-9)</option>
        <option value="10000000000">1e10 bits (~47min · 1e-10)</option>
        <option value="0">无限连续测试</option>
      </select>
      <label class="mono" style="display:flex;align-items:center;gap:4px;">
        <input type="checkbox" id="berSelfChk"> 理想自检源
      </label>
    </div>
    <div class="row">
      <button class="ok" style="flex:1" onclick="berAction('start')">▶ 发起误码测试</button>
      <button class="err" onclick="berAction('stop')">■ 停止</button>
      <button onclick="exportCsv('ber')">⬇ 导出报告</button>
    </div>
    <div class="progwrap"><div id="berProgBar" class="progbar"></div></div>
    <div class="summary" style="margin-top:8px;">
      <div class="kv"><div class="k">实时误码率 (BER)</div><div class="v" id="berValLbl">--</div></div>
      <div class="kv"><div class="k">误码 / 总比特数</div><div class="v" id="berCntLbl">0 / 0</div></div>
    </div>
    <div class="mono" id="berDetailLbl" style="margin-top:6px;">等待发起测试...</div>
  </div>

  <!-- Constellation Plot -->
  <div class="card">
    <h2><span>QPSK 星座图 (BRAM 快照)</span><span class="mono" id="iqMetricsLbl">EVM -- | SNR --</span></h2>
    <div class="row" style="margin-top:0">
      <select id="iqSrcSel">
        <option value="constellation" selected>载波恢复后 I/Q</option>
        <option value="timing">定时恢复后 (载波前)</option>
      </select>
      <select id="iqCntSel">
        <option value="1024">1024 点</option>
        <option value="2048" selected>2048 点</option>
        <option value="4096">4096 点</option>
        <option value="8192">8192 点</option>
      </select>
      <button class="pri" onclick="captureIQ()">📷 抓星座图</button>
      <button id="iqAutoBtn" onclick="toggleAutoIQ()">🔁 连拍</button>
      <button onclick="exportCsv('constellation')">⬇ CSV</button>
    </div>
    <canvas id="iqCanvas" width="360" height="360" style="max-width:380px;margin:8px auto 0 auto;"></canvas>
  </div>

  <!-- Raw ADC Waveform & 16K FFT -->
  <div class="card">
    <h2><span>ADC 原始波形 & 16K FFT 频谱</span><span class="mono" id="adcCapLbl">--</span></h2>
    <div class="row" style="margin-top:0">
      <select id="adcCntSel">
        <option value="4096">4096 点 (24.4kHz/bin)</option>
        <option value="8192">8192 点 (12.2kHz/bin)</option>
        <option value="16384" selected>16384 点 (6.1kHz/bin)</option>
      </select>
      <select id="adcZoomSel" onchange="redrawAdc()">
        <option value="256" selected>时域看前 256 点</option>
        <option value="1024">时域看前 1024 点</option>
        <option value="4096">时域看前 4096 点</option>
      </select>
      <button class="pri" onclick="captureAdc()">📈 抓波形+频谱</button>
      <button onclick="exportCsv('adc')">⬇ 导出 CSV</button>
    </div>
    <div class="label"><span>ADC 时域波形 (100 MSPS)</span><span class="mono" id="adcTimeInfo">--</span></div>
    <canvas id="adcWaveCanvas" width="660" height="190"></canvas>
    <div class="label"><span>FFT 频谱 (0 ~ 50 MHz, Hann 窗)</span><span class="mono" id="adcFftInfo">--</span></div>
    <canvas id="adcFftCanvas" width="660" height="200"></canvas>
  </div>
</div>

<!-- Tab 3: System & USB / Network Diagnostics -->
<div id="tab3" class="hidden">
  <div class="card">
    <h2><span>Cloudflare DDNS 自动域名</span><span id="ddnsBadge" class="badge">未配置</span></h2>
    <div class="mono" id="ddnsStatusLbl" style="margin-bottom:8px;">等待读取 DDNS 状态...</div>
    <div class="row" style="margin-top:0">
      <label class="mono" style="display:flex;align-items:center;gap:6px;">
        <input type="checkbox" id="ddnsEnChk"> 连上 Wi-Fi 后自动更新 A 记录（仅 DNS）
      </label>
    </div>
    <div class="label"><span>完整域名 (Record Name)</span><span class="mono" id="ddnsIpLbl">当前 IP: --</span></div>
    <div class="row" style="margin-top:4px"><input type="text" id="ddnsRecInput" style="flex:1" placeholder="例如: ezqpsk.yourdomain.com"></div>
    <div class="label"><span>Cloudflare API Token (Zone:DNS:Edit + Zone:Read)</span><span class="mono" id="ddnsTokHint"></span></div>
    <div class="row" style="margin-top:4px"><input type="text" id="ddnsTokInput" style="flex:1" placeholder="粘贴 API Token（留空保持已保存 Token）"></div>
    <div class="label"><span>Zone ID（可选，留空自动按域名识别） / TTL</span></div>
    <div class="row" style="margin-top:4px">
      <input type="text" id="ddnsZoneInput" style="flex:1" placeholder="可选: Zone ID">
      <select id="ddnsTtlSel">
        <option value="60" selected>TTL 60s</option>
        <option value="1">TTL Auto</option>
        <option value="120">TTL 120s</option>
      </select>
    </div>
    <div class="row">
      <button class="ok" style="flex:1" onclick="saveDdns(true)">💾 保存到 SD 并立即刷新</button>
      <button class="pri" onclick="triggerDdnsNow()">🔄 立即刷新</button>
    </div>
  </div>
  <div class="card">
    <div class="label" style="margin-top:0"><span>命令行直发（兼容原串口命令）</span></div>
    <div class="row">
      <input type="text" id="cliInput" style="flex:1" placeholder="例如: freq 7.0 或 vpp 10 或 slot 7">
      <button class="pri" onclick="runCliBox()">发送</button>
    </div>
    <div class="row">
      <button class="warn" onclick="resetState()">恢复出厂默认 (Slot 1)</button>
      <button onclick="loadSysInfo()">刷新硬件/网卡信息</button>
      <button class="err" onclick="rebootBoard()">重启板卡</button>
    </div>
  </div>
  <div class="card">
    <div class="label" style="margin-top:0"><span>寄存器读回 (0x43C0_0000)</span></div>
    <pre id="sysRegs">--</pre>
    <div class="label"><span>网络接口 (eth0 / wlan0)</span></div>
    <pre id="sysIp">--</pre>
    <div class="label"><span>USB 设备列表 (lsusb — 插上无线网卡后看这里)</span></div>
    <pre id="sysUsb">--</pre>
    <div class="label"><span>无线网卡 & 热点状态 (iw / hostapd)</span></div>
    <pre id="sysWlan">--</pre>
    <div class="label"><span>内核网络/USB 日志 (dmesg)</span></div>
    <pre id="sysDmesg">--</pre>
  </div>
</div>

<div id="toast" class="toast"></div>

<script>
let ST = null;
let LAST_ADC = null;
let CUR_TAB = 0;
let AUTO_IQ_TIMER = null;

function gid(id){ return document.getElementById(id); }
function toast(msg, isErr){
  const t = gid('toast');
  t.textContent = msg;
  t.style.background = isErr ? '#dc2626' : '#0284c7';
  t.classList.add('show');
  clearTimeout(window._tt);
  window._tt = setTimeout(()=>t.classList.remove('show'), 2200);
}
function showTab(idx){
  CUR_TAB = idx;
  [0,1,2,3].forEach(i=>{
    gid('tab'+i).classList.toggle('hidden', i!==idx);
    gid('tabBtn'+i).classList.toggle('active', i===idx);
  });
  if(idx===2) pollTelemetry();
  if(idx===3) loadSysInfo();
}
function stepFreq(delta){
  let cur = parseFloat(gid('freqInput').value || '7.0');
  let nxt = Math.max(0.01, Math.min(45.0, Math.round((cur + delta)*1000)/1000));
  sendCmd('freq ' + nxt);
}
function toggleBit(name){
  if(!ST) return;
  const map = {tx:'tx_en', rx:'rx_en', ber:'ber_en', self:'ber_selftest'};
  sendCmd(name + ' ' + (ST.cfg[map[name]] ? 0 : 1));
}
async function apiPost(url, body){
  const r = await fetch(url, {
    method:'POST',
    headers:{'Content-Type':'application/json'},
    body: JSON.stringify(body || {})
  });
  return await r.json();
}
async function sendCmd(cmd){
  try{
    const res = await apiPost('/api/cmd', {cmd});
    if(res.status) renderStatus(res.status);
    toast(res.msg || (res.ok?'OK':'Error'), !res.ok);
  }catch(e){ toast('通信失败: '+e, true); }
}
async function saveState(){
  try{
    const res = await apiPost('/api/save', {});
    if(res.status) renderStatus(res.status);
    toast(res.msg || '已保存', !res.ok);
  }catch(e){ toast('保存失败: '+e, true); }
}
async function resetState(){
  if(!confirm('确认清除已保存配置并恢复默认 Slot 1？')) return;
  const res = await apiPost('/api/reset', {});
  if(res.status) renderStatus(res.status);
  toast(res.msg || '已恢复默认', !res.ok);
}
async function rebootBoard(){
  if(!confirm('确认重启 AX7020 开发板？（未保存的参数会丢失）')) return;
  await apiPost('/api/reboot', {});
  toast('板卡正在重启，约 10 秒后刷新页面');
}
function runCliBox(){
  const v = gid('cliInput').value.trim();
  if(v){ sendCmd(v); gid('cliInput').value=''; }
}
function exportCsv(kind){
  window.location.href = '/api/export?type=' + encodeURIComponent(kind);
}

function renderStatus(s){
  ST = s;
  const pb = gid('plBadge');
  if(s.pl_online){
    pb.textContent = (s.simulated ? 'SIM ' : 'PL ') + s.pl_magic + (s.telemetry_v2 ? ' v2.1' : '');
    pb.className = 'badge ok';
  }else{
    pb.textContent = 'PL 异常 ' + s.pl_magic;
    pb.className = 'badge err';
  }
  const db = gid('dirtyBadge');
  db.textContent = s.dirty ? '未保存' : '已保存';
  db.className = 'badge ' + (s.dirty ? 'warn' : 'ok');
  gid('saveHint').textContent = s.last_save_msg || '';

  const modeTag = s.cfg.tx_en ? s.mode_name : 'TX OFF (0V)';
  gid('sumMode').textContent = modeTag + ' · S' + s.cur_slot + (s.custom_override ? '*' : '');
  if(!s.cfg.tx_en) gid('sumMetric').textContent = 'RX=' + s.cfg.rx_en + ' BER=' + s.cfg.ber_en;
  else if(s.cfg.tx_mode === 0) gid('sumMetric').textContent = s.calc.qpsk_vrms + ' Vrms (g=' + s.cfg.tx_gain_q8 + ')';
  else if(s.cfg.tx_mode === 1) gid('sumMetric').textContent = s.calc.freq_mhz + ' MHz / ' + s.calc.sine_vpp + ' Vpp';
  else if(s.cfg.tx_mode === 2) gid('sumMetric').textContent = s.calc.dc_v + ' V (' + s.cfg.dc_code + ')';
  else gid('sumMetric').textContent = '0 V';

  const pg = gid('presetGrid');
  if(pg.children.length !== s.presets.length){
    pg.innerHTML = '';
    s.presets.forEach(p=>{
      const b = document.createElement('button');
      b.id = 'slotBtn' + p.slot_id;
      b.textContent = '[' + p.slot_id + '] ' + p.name;
      b.onclick = ()=>sendCmd('slot ' + p.slot_id);
      pg.appendChild(b);
    });
  }
  s.presets.forEach(p=>{
    const b = gid('slotBtn' + p.slot_id);
    if(b) b.classList.toggle('active', p.slot_id === s.cur_slot && !s.custom_override);
  });

  gid('mPrbs').classList.toggle('active', s.cfg.tx_en && s.cfg.tx_mode === 0);
  gid('mSine').classList.toggle('active', s.cfg.tx_en && s.cfg.tx_mode === 1);
  gid('mDc').classList.toggle('active',   s.cfg.tx_en && s.cfg.tx_mode === 2);
  gid('mOff').classList.toggle('active',  !s.cfg.tx_en);

  gid('tTx').classList.toggle('on', !!s.cfg.tx_en);
  gid('tRx').classList.toggle('on', !!s.cfg.rx_en);
  gid('tBer').classList.toggle('on', !!s.cfg.ber_en);
  gid('tSelf').classList.toggle('on', !!s.cfg.ber_selftest);
  gid('tTx').textContent   = 'TX: ' + (s.cfg.tx_en?'开':'关');
  gid('tRx').textContent   = 'RX: ' + (s.cfg.rx_en?'开':'关');
  gid('tBer').textContent  = 'BER: ' + (s.cfg.ber_en?'开':'关');
  gid('tSelf').textContent = '自检: ' + (s.cfg.ber_selftest?'开':'关');

  gid('qpskValLbl').textContent = s.cfg.tx_gain_q8 + ' (~' + s.calc.qpsk_vrms + ' Vrms)';
  gid('gainSlider').value = Math.min(2500, s.cfg.tx_gain_q8);
  gid('gainInput').value = s.cfg.tx_gain_q8;
  gid('qpskVrmsInput').value = s.calc.qpsk_vrms;

  gid('freqValLbl').textContent = s.calc.freq_mhz + ' MHz';
  gid('freqSlider').value = Math.min(20, Math.max(0.1, s.calc.freq_mhz));
  gid('freqInput').value = s.calc.freq_mhz;

  gid('ampValLbl').textContent = s.cfg.sine_amp + ' (~' + s.calc.sine_vpp + ' Vpp / ' + s.calc.sine_vrms + ' Vrms)';
  gid('ampSlider').value = s.cfg.sine_amp;
  gid('ampInput').value = s.cfg.sine_amp;
  gid('vppInput').value = s.calc.sine_vpp;

  gid('dcValLbl').textContent = s.cfg.dc_code + ' (~' + s.calc.dc_v + ' V)';
  gid('dcSlider').value = s.cfg.dc_code;
  gid('dcInput').value = s.cfg.dc_code;
  gid('dcvInput').value = s.calc.dc_v;

  gid('regSummary').textContent = 'R0=' + s.regs.R0;
  gid('sysRegs').textContent = 'R0=' + s.regs.R0 + '  R1=' + s.regs.R1 + '\nR2=' + s.regs.R2 + '  R3=' + s.regs.R3;
}

// --- Telemetry & 1e-9 BER ---
function setLed(id, on, bad){
  const el = gid(id);
  el.classList.toggle('on', !!on && !bad);
  el.classList.toggle('bad', !!bad);
}
async function pollTelemetry(){
  try{
    const r = await fetch('/api/telemetry');
    const t = await r.json();
    if(!t.supported){
      gid('berStateBadge').textContent = '需 v2.1 bit';
      return;
    }
    setLed('ledSig', t.rx.signal_present, false);
    setLed('ledTim', t.rx.timing_lock, false);
    setLed('ledCar', t.rx.carrier_lock, false);
    setLed('ledSyn', t.rx.rx_sync, false);
    setLed('ledAll', t.rx.rx_lock, false);
    const clipBad = t.adc.clip > 0;
    setLed('ledClip', !clipBad, clipBad);
    gid('ledClip').textContent = clipBad ? ('ADC 削顶 (' + t.adc.clip + ')') : 'ADC 正常';

    gid('rxFreqLbl').textContent = '频偏: ' + (t.rx.freq_offset_khz >= 0 ? '+' : '') + t.rx.freq_offset_khz + ' kHz';
    gid('adcVppLbl').textContent = t.adc.vpp + ' Vpp';
    gid('adcSpanLbl').textContent = t.adc.min + '..' + t.adc.max;
    gid('adcClipLbl').textContent = t.adc.clip;

    const b = t.ber;
    const bs = gid('berStateBadge');
    if(b.running){ bs.textContent = '测试中 ' + b.progress_pct + '%'; bs.className = 'badge warn'; }
    else if(b.done){ bs.textContent = '已达标完成'; bs.className = 'badge ok'; }
    else { bs.textContent = '空闲'; bs.className = 'badge'; }

    gid('berProgBar').style.width = (b.target_bits > 0 ? b.progress_pct : (b.running ? 100 : 0)) + '%';
    gid('berValLbl').textContent = b.ber_str;
    gid('berCntLbl').textContent = b.err_bits.toLocaleString() + ' / ' + b.total_bits.toLocaleString();
    const eta = b.eta_sec !== null ? (' | 剩余约 ' + b.eta_sec + 's') : '';
    gid('berDetailLbl').textContent =
      '帧数: ' + b.frames.toLocaleString() +
      ' | 失锁: ' + b.loss_cnt +
      ' | 耗时: ' + (b.elapsed_ms / 1000).toFixed(1) + 's' +
      ' | 速率: ' + b.rate_mbps + ' Mbps' + eta +
      (b.selftest ? ' [自检源]' : ' [真实链路]');
  }catch(e){}
}
async function berAction(action){
  const target_bits = parseInt(gid('berTargetSel').value, 10);
  const selftest = gid('berSelfChk').checked;
  try{
    const res = await apiPost('/api/ber', {action, target_bits, selftest});
    toast(res.msg || 'OK', !res.ok);
    pollTelemetry();
  }catch(e){ toast('BER 操作失败: '+e, true); }
}

// --- Constellation Plot ---
function drawConstellation(ptsI, ptsQ, metrics){
  const cv = gid('iqCanvas');
  const ctx = cv.getContext('2d');
  const W = cv.width, H = cv.height;
  ctx.fillStyle = '#08101e';
  ctx.fillRect(0, 0, W, H);

  let maxAbs = 100;
  for(let k=0;k<ptsI.length;k++){
    const a = Math.max(Math.abs(ptsI[k]), Math.abs(ptsQ[k]));
    if(a > maxAbs) maxAbs = a;
  }
  const lim = maxAbs * 1.15;
  const cx = W/2, cy = H/2, scale = (W * 0.44) / lim;

  // Grid & axes
  ctx.strokeStyle = '#1e293b'; ctx.lineWidth = 1;
  [0.25, 0.5, 0.75, 1.0].forEach(f=>{
    ctx.beginPath(); ctx.arc(cx, cy, W*0.44*f, 0, Math.PI*2); ctx.stroke();
  });
  ctx.strokeStyle = '#334155';
  ctx.beginPath(); ctx.moveTo(0, cy); ctx.lineTo(W, cy); ctx.moveTo(cx, 0); ctx.lineTo(cx, H); ctx.stroke();

  // Points
  ctx.fillStyle = 'rgba(56, 189, 248, 0.65)';
  for(let k=0;k<ptsI.length;k++){
    const x = cx + ptsI[k] * scale;
    const y = cy - ptsQ[k] * scale;
    ctx.fillRect(x-1, y-1, 2.5, 2.5);
  }
  ctx.fillStyle = '#94a3b8'; ctx.font = '11px monospace';
  ctx.fillText('I (+)', W-34, cy-6);
  ctx.fillText('Q (+)', cx+6, 14);
  gid('iqMetricsLbl').textContent = 'EVM ' + metrics.evm_pct + '% | SNR ' + metrics.snr_db + ' dB (' + metrics.count + ' pts)';
}
async function captureIQ(){
  const src = gid('iqSrcSel').value;
  const count = parseInt(gid('iqCntSel').value, 10);
  try{
    const res = await apiPost('/api/capture', {src, count});
    if(!res.ok){ toast(res.msg || '抓数失败', true); return; }
    drawConstellation(res.data.i, res.data.q, res.data.metrics);
    if(!AUTO_IQ_TIMER) toast(res.msg);
  }catch(e){ toast('抓星座图失败: '+e, true); }
}
function toggleAutoIQ(){
  const btn = gid('iqAutoBtn');
  if(AUTO_IQ_TIMER){
    clearInterval(AUTO_IQ_TIMER);
    AUTO_IQ_TIMER = null;
    btn.classList.remove('active');
  }else{
    btn.classList.add('active');
    captureIQ();
    AUTO_IQ_TIMER = setInterval(()=>{ if(CUR_TAB===2 && document.visibilityState==='visible') captureIQ(); }, 1000);
  }
}

// --- Pure JS Radix-2 FFT (fast even for 16,384 points: ~15 ms) ---
function fftRadix2(re, im){
  const n = re.length;
  for(let i=1, j=0; i<n; i++){
    let bit = n >> 1;
    for(; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if(i < j){
      let t = re[i]; re[i] = re[j]; re[j] = t;
      t = im[i]; im[i] = im[j]; im[j] = t;
    }
  }
  for(let len=2; len<=n; len<<=1){
    const ang = -2 * Math.PI / len;
    const wlenRe = Math.cos(ang), wlenIm = Math.sin(ang);
    for(let i=0; i<n; i+=len){
      let wRe = 1, wIm = 0;
      const half = len >> 1;
      for(let j=0; j<half; j++){
        const uRe = re[i+j], uIm = im[i+j];
        const vRe = re[i+j+half]*wRe - im[i+j+half]*wIm;
        const vIm = re[i+j+half]*wIm + im[i+j+half]*wRe;
        re[i+j] = uRe + vRe; im[i+j] = uIm + vIm;
        re[i+j+half] = uRe - vRe; im[i+j+half] = uIm - vIm;
        const nwRe = wRe*wlenRe - wIm*wlenIm;
        wIm = wRe*wlenIm + wIm*wlenRe;
        wRe = nwRe;
      }
    }
  }
}

function redrawAdc(){
  if(!LAST_ADC) return;
  const s = LAST_ADC.samples;
  const m = LAST_ADC.metrics;
  const zoom = Math.min(s.length, parseInt(gid('adcZoomSel').value, 10));

  // 1. Time-domain canvas
  const wcv = gid('adcWaveCanvas');
  const wctx = wcv.getContext('2d');
  const W = wcv.width, H = wcv.height;
  wctx.fillStyle = '#08101e'; wctx.fillRect(0, 0, W, H);
  wctx.strokeStyle = '#1e293b'; wctx.lineWidth = 1;
  [0.25, 0.5, 0.75].forEach(f=>{ wctx.beginPath(); wctx.moveTo(0, H*f); wctx.lineTo(W, H*f); wctx.stroke(); });

  wctx.strokeStyle = '#38bdf8'; wctx.lineWidth = 1.4;
  wctx.beginPath();
  for(let i=0;i<zoom;i++){
    const x = (i / (zoom - 1)) * (W - 8) + 4;
    const y = H - 8 - (s[i] / 1023.0) * (H - 16);
    if(i===0) wctx.moveTo(x, y); else wctx.lineTo(x, y);
  }
  wctx.stroke();
  gid('adcTimeInfo').textContent = 'Vpp=' + m.vpp + 'V | RMS=' + m.rms_v + 'V | min..max=' + m.min + '..' + m.max + ' | 窗口=' + (zoom*0.01).toFixed(2) + 'us';

  // 2. FFT spectrum (nearest power of 2 <= s.length, up to 16384)
  let N = 1;
  while((N << 1) <= s.length) N <<= 1;
  const re = new Float64Array(N);
  const im = new Float64Array(N);
  const mean = m.mean;
  for(let i=0;i<N;i++){
    const win = 0.5 * (1 - Math.cos(2 * Math.PI * i / (N - 1))); // Hann
    re[i] = ((s[i] - mean) / 512.0) * win;
  }
  fftRadix2(re, im);

  const half = N >> 1;
  const mags = new Float64Array(half);
  let peakBin = 1, peakDb = -160;
  for(let k=1;k<half;k++){
    const amp = (2.0 / (N * 0.5)) * Math.hypot(re[k], im[k]);
    const db = 20 * Math.log10(Math.max(amp, 1e-7));
    mags[k] = db;
    if(db > peakDb){ peakDb = db; peakBin = k; }
  }
  const peakMhz = (peakBin * 100.0 / N).toFixed(3);
  const dfKhz = (100000.0 / N).toFixed(2);

  const fcv = gid('adcFftCanvas');
  const fctx = fcv.getContext('2d');
  const FW = fcv.width, FH = fcv.height;
  fctx.fillStyle = '#08101e'; fctx.fillRect(0, 0, FW, FH);
  // Grid: 0..50 MHz (every 5 MHz), -100..0 dBFS
  fctx.strokeStyle = '#1e293b'; fctx.lineWidth = 1;
  for(let f=5;f<50;f+=5){
    const x = (f/50.0)*FW;
    fctx.beginPath(); fctx.moveTo(x, 0); fctx.lineTo(x, FH); fctx.stroke();
  }
  [-20,-40,-60,-80].forEach(db=>{
    const y = (-db / 100.0) * (FH - 18) + 6;
    fctx.beginPath(); fctx.moveTo(0, y); fctx.lineTo(FW, y); fctx.stroke();
  });

  // Downsample buckets to pixel width (max-hold per pixel so narrow tones never vanish!)
  fctx.strokeStyle = '#22c55e'; fctx.lineWidth = 1.3;
  fctx.beginPath();
  for(let px=0; px<FW; px++){
    const k0 = Math.max(1, Math.floor(px * half / FW));
    const k1 = Math.max(k0 + 1, Math.floor((px + 1) * half / FW));
    let mxDb = -100;
    for(let k=k0; k<k1 && k<half; k++) if(mags[k] > mxDb) mxDb = mags[k];
    const y = Math.min(FH - 14, Math.max(6, (-mxDb / 100.0) * (FH - 18) + 6));
    if(px===0) fctx.moveTo(px, y); else fctx.lineTo(px, y);
  }
  fctx.stroke();

  fctx.fillStyle = '#94a3b8'; fctx.font = '10px monospace';
  for(let f=0;f<=50;f+=10){
    fctx.fillText(f+'M', Math.min(FW-22, (f/50.0)*FW + 2), FH - 3);
  }
  // Peak marker
  const pxPeak = (peakBin / half) * FW;
  const pyPeak = Math.min(FH - 14, Math.max(6, (-peakDb / 100.0) * (FH - 18) + 6));
  fctx.fillStyle = '#f59e0b';
  fctx.beginPath(); fctx.arc(pxPeak, pyPeak, 3.5, 0, Math.PI*2); fctx.fill();
  fctx.fillText(peakMhz + ' MHz (' + peakDb.toFixed(1) + ' dBFS)', Math.min(FW-150, pxPeak + 6), Math.max(16, pyPeak - 4));

  gid('adcFftInfo').textContent = '主峰 ' + peakMhz + ' MHz (' + peakDb.toFixed(1) + ' dBFS) | N=' + N + ' | Δf=' + dfKhz + ' kHz';
  gid('adcCapLbl').textContent = s.length + ' pts (' + (s.length * 0.01).toFixed(1) + ' us)';
}

async function captureAdc(){
  const count = parseInt(gid('adcCntSel').value, 10);
  try{
    const res = await apiPost('/api/capture', {src:'adc', count});
    if(!res.ok){ toast(res.msg || '抓波形失败', true); return; }
    LAST_ADC = res.data;
    redrawAdc();
    toast(res.msg);
  }catch(e){ toast('抓波形失败: '+e, true); }
}

async function refreshAll(){
  try{
    const r = await fetch('/api/status');
    renderStatus(await r.json());
  }catch(e){ toast('刷新失败', true); }
  if(CUR_TAB === 2) pollTelemetry();
}
async function loadDdns(){
  try{
    const r = await fetch('/api/ddns');
    const d = await r.json();
    gid('ddnsEnChk').checked = !!d.enabled;
    gid('ddnsRecInput').value = d.record || '';
    gid('ddnsZoneInput').value = d.zone_id || '';
    gid('ddnsTtlSel').value = String(d.ttl || 60);
    gid('ddnsTokHint').textContent = d.has_token ? ('已存 ' + d.token_hint) : '未设置';
    gid('ddnsIpLbl').textContent = '当前 IP: ' + (d.current_ip || '--');
    const st = d.status || {};
    const b = gid('ddnsBadge');
    if(!st.bin_ready){ b.textContent='缺少 cf_ddns'; b.className='badge warn'; }
    else if(st.ok === true){ b.textContent='已同步'; b.className='badge ok'; }
    else if(st.ok === false){ b.textContent='更新失败'; b.className='badge err'; }
    else { b.textContent=d.enabled?'待刷新':'未启用'; b.className='badge'; }
    gid('ddnsStatusLbl').textContent = (st.updated_at ? '['+st.updated_at+'] ' : '') + (st.msg || '--');
  }catch(e){}
}
async function saveDdns(runNow){
  try{
    const body = {
      action: runNow ? 'save_and_update' : 'save',
      enabled: gid('ddnsEnChk').checked,
      record: gid('ddnsRecInput').value.trim(),
      api_token: gid('ddnsTokInput').value.trim(),
      zone_id: gid('ddnsZoneInput').value.trim(),
      ttl: parseInt(gid('ddnsTtlSel').value, 10) || 60,
    };
    const res = await apiPost('/api/ddns', body);
    gid('ddnsTokInput').value = '';
    toast(res.msg || (res.ok ? '成功' : '失败'), !res.ok);
    loadDdns();
  }catch(e){ toast('DDNS 保存失败: '+e, true); }
}
async function triggerDdnsNow(){
  try{
    const res = await apiPost('/api/ddns', {action:'update'});
    toast(res.msg || (res.ok ? '已刷新' : '失败'), !res.ok);
    loadDdns();
  }catch(e){ toast('DDNS 刷新失败: '+e, true); }
}

async function loadSysInfo(){
  loadDdns();
  try{
    const r = await fetch('/api/sysinfo');
    const d = await r.json();
    gid('sysIp').textContent = (d.ip_addr || '--') + '\nUptime: ' + d.uptime + '\n' + d.mem;
    gid('sysUsb').textContent = d.usb || '(empty)';
    gid('sysWlan').textContent = (d.wlan || '') + (d.wifi_log ? '\n--- WiFi AP Log ---\n' + d.wifi_log : '');
    gid('sysDmesg').textContent = d.dmesg_usb_net || '(empty)';
  }catch(e){ toast('读取系统信息失败', true); }
}

refreshAll();
setInterval(()=>{
  if(document.visibilityState !== 'visible') return;
  if(CUR_TAB === 2) pollTelemetry();
}, 1000);
setInterval(()=>{
  if(document.visibilityState !== 'visible') return;
  refreshAll();
}, 3000);
</script>
</body>
</html>
"""


class ReusableTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def make_handler(ctrl, ddns_mgr):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send_json(self, obj, code=200):
            data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            if path in ("/", "/index.html"):
                body = INDEX_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if path == "/api/status":
                self._send_json(ctrl.get_status())
                return
            if path == "/api/telemetry":
                self._send_json(ctrl.get_telemetry())
                return
            if path == "/api/sysinfo":
                self._send_json(get_system_info())
                return
            if path == "/api/ddns":
                self._send_json(ddns_mgr.get_public_state())
                return
            if path == "/api/export":
                qs = urllib.parse.parse_qs(parsed.query)
                kind = qs.get("type", ["ber"])[0]
                fname, content = ctrl.build_export_csv(kind)
                if not fname:
                    self.send_response(404)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.end_headers()
                    self.wfile.write(f"No captured '{kind}' data yet. Capture first!".encode("utf-8"))
                    return
                raw = content.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/csv; charset=utf-8")
                self.send_header("Content-Disposition", f'attachment; filename="{fname}"')
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            self.send_error(404)

        def do_POST(self):
            path = urllib.parse.urlparse(self.path).path
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                body = {}

            if path == "/api/cmd":
                ok, msg = ctrl.exec_command(str(body.get("cmd", "")))
                self._send_json({"ok": ok, "msg": msg, "status": ctrl.get_status()})
                return
            if path == "/api/ber":
                ok, msg = ctrl.ber_control(
                    str(body.get("action", "stop")),
                    int(body.get("target_bits", 1000000000)),
                    bool(body.get("selftest", False)),
                )
                self._send_json({"ok": ok, "msg": msg, "telemetry": ctrl.get_telemetry()})
                return
            if path == "/api/capture":
                ok, msg, data = ctrl.capture_snapshot(
                    str(body.get("src", "adc")),
                    int(body.get("count", 4096)),
                )
                self._send_json({"ok": ok, "msg": msg, "data": data})
                return
            if path == "/api/save":
                ok, msg = ctrl.save_to_sd()
                self._send_json({"ok": ok, "msg": msg, "status": ctrl.get_status()})
                return
            if path == "/api/reset":
                ok, msg = ctrl.clear_saved_sd()
                self._send_json({"ok": ok, "msg": msg, "status": ctrl.get_status()})
                return
            if path == "/api/reboot":
                self._send_json({"ok": True, "msg": "Rebooting..."})
                threading.Timer(0.5, lambda: subprocess.run(["reboot"])).start()
                return
            if path == "/api/ddns":
                act = str(body.get("action", "update"))
                if act in ("save", "save_and_update"):
                    ok, msg = ddns_mgr.save_config(body)
                    if ok and act == "save_and_update":
                        ok2, msg2 = ddns_mgr.update_now(force=True)
                        self._send_json({"ok": ok2, "msg": f"{msg} | {msg2}", "ddns": ddns_mgr.get_public_state()})
                        return
                    self._send_json({"ok": ok, "msg": msg, "ddns": ddns_mgr.get_public_state()})
                    return
                ok, msg = ddns_mgr.update_now(force=True)
                self._send_json({"ok": ok, "msg": msg, "ddns": ddns_mgr.get_public_state()})
                return
            self.send_error(404)

    return Handler


def main():
    parser = argparse.ArgumentParser(description="Ez_QPSK Linux Web & Instrument Controller")
    parser.add_argument("--port", type=int, default=80, help="HTTP listen port (default 80)")
    parser.add_argument("--host", default="0.0.0.0", help="HTTP bind address")
    parser.add_argument("--simulate", action="store_true", help="Run without /dev/mem hardware")
    parser.add_argument("--cli", nargs="+", help="Send a single command to running daemon via HTTP")
    args = parser.parse_args()

    if args.cli:
        import urllib.request
        cmd_str = " ".join(args.cli)
        url = f"http://127.0.0.1:{args.port}/api/cmd"
        req = urllib.request.Request(
            url, data=json.dumps({"cmd": cmd_str}).encode("utf-8"),
            headers={"Content-Type": "application/json"}, method="POST"
        )
        try:
            with urllib.request.urlopen(req, timeout=3) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                print(data.get("msg", ""))
                st = data.get("status", {})
                if st:
                    print(json.dumps({
                        "slot": st.get("cur_slot"),
                        "mode": st.get("mode_name"),
                        "calc": st.get("calc"),
                        "regs": st.get("regs"),
                    }, indent=2, ensure_ascii=False))
                sys.exit(0 if data.get("ok") else 1)
        except Exception as exc:
            print(f"[ERR] Failed to reach siggen daemon on port {args.port}: {exc}", file=sys.stderr)
            sys.exit(1)

    ctrl = PlController(simulate=args.simulate)
    ddns_mgr = DdnsManager(ctrl)
    stop_evt = threading.Event()
    t_gpio = threading.Thread(target=gpio_worker, args=(ctrl, stop_evt), daemon=True)
    t_gpio.start()
    t_ddns = threading.Thread(target=ddns_worker, args=(ddns_mgr, stop_evt), daemon=True)
    t_ddns.start()
    if not ctrl.pl.simulate:
        t_mdns = threading.Thread(target=mdns_worker, args=(stop_evt, "ezqpsk.local"), daemon=True)
        t_mdns.start()

    online, magic = ctrl.pl_online()
    print(f"[siggen_web] Starting HTTP server on http://{args.host}:{args.port} "
          f"(PL online={online}, magic=0x{magic:04X}, v2.1={ctrl.has_telemetry()}, sim={ctrl.pl.simulate})",
          flush=True)

    srv = ReusableTCPServer((args.host, args.port), make_handler(ctrl, ddns_mgr))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop_evt.set()
        srv.server_close()
        ctrl.pl.close()
        ctrl.gpio.close()


if __name__ == "__main__":
    main()
