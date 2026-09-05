#!/usr/bin/env python3
"""Generate reproducible coefficient and synchronization assets for the RX chain.

Requires Python 3 with NumPy and SciPy.  The files written by this script are
generated build inputs and are deliberately not hand-maintained.
"""

from __future__ import annotations

import math
from pathlib import Path

try:
    import numpy as np
    from scipy import signal
except ImportError as exc:  # Keep the failure actionable on a clean host.
    raise SystemExit("gen_rx_assets.py requires NumPy and SciPy (pip install numpy scipy)") from exc


ROOT = Path(__file__).resolve().parents[2]
COEFF_DIR = ROOT / "IP" / "coeff"
ASSET_DIR = ROOT / "artifacts" / "rx_assets"

FS_DECIM_HZ = 100_000_000.0
DECIM_PASSBAND_HZ = 1_500_000.0
DECIM_STOPBAND_HZ = 5_000_000.0
DECIM_RIPPLE_DB_MAX = 0.10
DECIM_STOP_ATTEN_DB_MIN = 60.0

RRC_FS_HZ = 10_000_000.0
RRC_SYMBOL_RATE_HZ = 2_000_000.0
RRC_SPS = 5
RRC_BETA = 0.50
RRC_SPAN_SYMBOLS = 8
RRC_TAPS = 41

COEFF_WIDTH = 18
COEFF_FRAC = 17
COEFF_SCALE = 1 << COEFF_FRAC
COEFF_MIN = -(1 << (COEFF_WIDTH - 1))
COEFF_MAX = (1 << (COEFF_WIDTH - 1)) - 1
SYNC_WORD = 0x3897_DDCA_927A_314C
SYNC_SYMBOLS = 32


def quantize_q1_17(taps: np.ndarray, enforce_dc_gain: bool = False) -> np.ndarray:
    """Round floating taps to signed Q1.17 and optionally force an exact DC gain."""
    quantized = np.rint(np.asarray(taps, dtype=np.float64) * COEFF_SCALE).astype(np.int64)
    if enforce_dc_gain:
        if quantized.size % 2 != 1:
            raise ValueError("exact DC-gain correction requires an odd number of taps")
        quantized[quantized.size // 2] += COEFF_SCALE - int(quantized.sum())
    if np.any(quantized < COEFF_MIN) or np.any(quantized > COEFF_MAX):
        raise ValueError("Q1.17 coefficient overflow")
    if not np.any(quantized):
        raise ValueError("all quantized coefficients are zero")
    return quantized


def decim_metrics(taps_q: np.ndarray) -> tuple[float, float]:
    """Return passband ripple and minimum stopband attenuation in dB."""
    eval_hz = np.linspace(0.0, FS_DECIM_HZ / 2.0, 262_145)
    _, response = signal.freqz(taps_q.astype(np.float64) / COEFF_SCALE,
                               worN=2.0 * np.pi * eval_hz / FS_DECIM_HZ)
    magnitude = np.maximum(np.abs(response), 1.0e-15)
    db = 20.0 * np.log10(magnitude)
    passband_db = db[eval_hz <= DECIM_PASSBAND_HZ]
    stopband_db = db[eval_hz >= DECIM_STOPBAND_HZ]
    ripple_db = float(passband_db.max() - passband_db.min())
    attenuation_db = float(-stopband_db.max())
    return ripple_db, attenuation_db


def make_decim_fir() -> tuple[np.ndarray, float, float]:
    """Design the shortest odd-length equiripple FIR meeting post-quantization limits."""
    ripple_linear = (10.0 ** (DECIM_RIPPLE_DB_MAX / 20.0) - 1.0) / (
        10.0 ** (DECIM_RIPPLE_DB_MAX / 20.0) + 1.0
    )
    stop_linear = 10.0 ** (-DECIM_STOP_ATTEN_DB_MIN / 20.0)
    stop_weight = ripple_linear / stop_linear
    for tap_count in range(31, 402, 2):
        candidate = signal.remez(
            tap_count,
            [0.0, DECIM_PASSBAND_HZ, DECIM_STOPBAND_HZ, FS_DECIM_HZ / 2.0],
            [1.0, 0.0],
            weight=[1.0, stop_weight],
            fs=FS_DECIM_HZ,
            maxiter=1_000,
        )
        candidate /= candidate.sum()
        quantized = quantize_q1_17(candidate, enforce_dc_gain=True)
        ripple_db, attenuation_db = decim_metrics(quantized)
        if ripple_db <= DECIM_RIPPLE_DB_MAX and attenuation_db >= DECIM_STOP_ATTEN_DB_MIN:
            return quantized, ripple_db, attenuation_db
    raise RuntimeError("no FIR design through 401 taps met the quantized requirements")


def make_rrc() -> np.ndarray:
    """Create the specified 41-tap, beta=0.5 root-raised-cosine pulse."""
    sample_index = np.arange(-RRC_SPAN_SYMBOLS * RRC_SPS // 2,
                             RRC_SPAN_SYMBOLS * RRC_SPS // 2 + 1, dtype=np.float64)
    time_symbols = sample_index / RRC_SPS
    taps = np.empty(RRC_TAPS, dtype=np.float64)
    singular_time = 1.0 / (4.0 * RRC_BETA)
    for index, time_value in enumerate(time_symbols):
        if abs(time_value) < 1.0e-14:
            taps[index] = 1.0 - RRC_BETA + 4.0 * RRC_BETA / math.pi
        elif abs(abs(time_value) - singular_time) < 1.0e-14:
            taps[index] = RRC_BETA / math.sqrt(2.0) * (
                (1.0 + 2.0 / math.pi) * math.sin(math.pi / (4.0 * RRC_BETA))
                + (1.0 - 2.0 / math.pi) * math.cos(math.pi / (4.0 * RRC_BETA))
            )
        else:
            numerator = (math.sin(math.pi * time_value * (1.0 - RRC_BETA))
                         + 4.0 * RRC_BETA * time_value
                         * math.cos(math.pi * time_value * (1.0 + RRC_BETA)))
            denominator = math.pi * time_value * (1.0 - (4.0 * RRC_BETA * time_value) ** 2)
            taps[index] = numerator / denominator
    taps /= math.sqrt(float(np.dot(taps, taps)))
    quantized = quantize_q1_17(taps)
    if quantized.size != RRC_TAPS:
        raise AssertionError("RRC tap count changed unexpectedly")
    return quantized


def write_coe(path: Path, taps_q: np.ndarray) -> None:
    """Write signed decimal coefficients in the FIR Compiler 7.2 COE format."""
    values = [str(int(value)) for value in taps_q]
    path.write_text(
        "; Xilinx FIR Compiler coefficient file\n"
        "; Generated by Tool/python/gen_rx_assets.py; signed Q1.17 coefficients\n"
        "radix=10;\n"
        "coefdata=\n"
        + ",\n".join(values) + ";\n",
        encoding="ascii",
        newline="\n",
    )


def write_response_csv(path: Path, taps_q: np.ndarray, sample_rate_hz: float) -> None:
    """Write a compact frequency response of the quantized coefficients."""
    frequencies_hz = np.linspace(0.0, sample_rate_hz / 2.0, 50_001)
    _, response = signal.freqz(taps_q.astype(np.float64) / COEFF_SCALE,
                               worN=2.0 * np.pi * frequencies_hz / sample_rate_hz)
    magnitude = np.maximum(np.abs(response), 1.0e-15)
    db = 20.0 * np.log10(magnitude)
    with path.open("w", encoding="ascii", newline="\n") as output:
        output.write("frequency_hz,magnitude_db\n")
        for frequency, magnitude_db in zip(frequencies_hz, db):
            output.write(f"{frequency:.6f},{magnitude_db:.9f}\n")


def sync_symbols() -> list[int]:
    return [(SYNC_WORD >> (62 - 2 * index)) & 0x3 for index in range(SYNC_SYMBOLS)]


def rotate_symbol(raw_symbol: int, rotation: int) -> int:
    """Apply the four correction candidates defined in RX_CHAIN_SPEC section 8."""
    q_bit = (raw_symbol >> 1) & 1
    i_bit = raw_symbol & 1
    if rotation == 0:      # ROT_0: {q, i}
        return (q_bit << 1) | i_bit
    if rotation == 1:      # ROT_90: {~i, q}
        return ((i_bit ^ 1) << 1) | q_bit
    if rotation == 2:      # ROT_180: {~q, ~i}
        return ((q_bit ^ 1) << 1) | (i_bit ^ 1)
    if rotation == 3:      # ROT_270: {i, ~q}
        return (i_bit << 1) | (q_bit ^ 1)
    raise ValueError("rotation must be 0 through 3")


def write_sync_report(path: Path) -> tuple[int, int]:
    """Verify balance and all cyclic-shift/four-rotation symbol correlations."""
    reference = sync_symbols()
    counts = [reference.count(symbol) for symbol in range(4)]
    correlations: list[tuple[int, int, int]] = []
    for rotation in range(4):
        for shift in range(SYNC_SYMBOLS):
            match_count = sum(
                rotate_symbol(reference[(index + shift) % SYNC_SYMBOLS], rotation) == reference[index]
                for index in range(SYNC_SYMBOLS)
            )
            correlations.append((rotation, shift, match_count))
    non_identity = [entry for entry in correlations if entry[:2] != (0, 0)]
    worst_rotation, worst_shift, worst_matches = max(non_identity, key=lambda entry: entry[2])
    exact_non_identity = [entry for entry in non_identity if entry[2] == SYNC_SYMBOLS]
    if counts != [8, 8, 8, 8]:
        raise RuntimeError(f"SYNC_WORD is not balanced: {counts}")
    if exact_non_identity:
        raise RuntimeError(f"SYNC_WORD has a non-identity full correlation: {exact_non_identity}")
    with path.open("w", encoding="ascii", newline="\n") as output:
        output.write("RX synchronization-word verification\n")
        output.write(f"SYNC_WORD = 64'h{SYNC_WORD:016X}\n")
        output.write("symbol order = MSB-first, two bits per QPSK symbol\n\n")
        output.write("Symbol balance (symbol: count)\n")
        for symbol, count in enumerate(counts):
            output.write(f"  {symbol:02b}: {count}\n")
        output.write("\nCyclic-shift / quadrant-rotation match correlation (matches / 32)\n")
        output.write("rotation,shift,matches\n")
        for rotation, shift, match_count in correlations:
            output.write(f"ROT_{rotation * 90},{shift},{match_count}\n")
        output.write("\n")
        output.write("identity ROT_0 shift=0 matches 32/32\n")
        output.write(f"worst non-identity correlation = {worst_matches}/32 "
                     f"(ROT_{worst_rotation * 90}, shift {worst_shift})\n")
        output.write("non-identity full match = none (PASS)\n")
    return worst_matches, len(exact_non_identity)


def main() -> None:
    COEFF_DIR.mkdir(parents=True, exist_ok=True)
    ASSET_DIR.mkdir(parents=True, exist_ok=True)

    decim_q, ripple_db, attenuation_db = make_decim_fir()
    rrc_q = make_rrc()
    write_coe(COEFF_DIR / "rx_decim_100m_to_10m.coe", decim_q)
    write_coe(COEFF_DIR / "rx_rrc_beta050_5sps.coe", rrc_q)
    write_response_csv(ASSET_DIR / "rx_decim_response.csv", decim_q, FS_DECIM_HZ)
    write_response_csv(ASSET_DIR / "rx_rrc_response.csv", rrc_q, RRC_FS_HZ)
    worst_matches, exact_count = write_sync_report(ASSET_DIR / "rx_sync_report.txt")

    rrc_energy = float(np.dot(rrc_q / COEFF_SCALE, rrc_q / COEFF_SCALE))
    print(f"Decimation FIR taps: {decim_q.size}")
    print(f"Decimation FIR quantized DC gain: {decim_q.sum() / COEFF_SCALE:.9f}")
    print(f"Decimation FIR passband ripple: {ripple_db:.6f} dB")
    print(f"Decimation FIR stopband attenuation: {attenuation_db:.6f} dB")
    print(f"RRC taps: {rrc_q.size}")
    print(f"RRC quantized energy: {rrc_energy:.9f}")
    print(f"SYNC worst non-identity correlation: {worst_matches}/{SYNC_SYMBOLS}")
    print(f"SYNC non-identity full correlations: {exact_count}")


if __name__ == "__main__":
    main()
