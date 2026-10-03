#!/usr/bin/env python3
"""Decode external-RX ILA CSV exports using the public RX result probes."""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
import statistics
from pathlib import Path
from typing import Iterable


DEFAULT_SAMPLE_RATE_HZ = 100_000_000.0
DEFAULT_ADC_BAND_CENTER_HZ = 7_000_000.0
DEFAULT_ADC_BAND_WIDTH_HZ = 4_000_000.0
ADC_INPUT_PRESENT_SPAN = 16
ADC_INPUT_BAND_RATIO_HINT = 0.08


def parse_int_cell(text: str, default_base: int | None = None) -> tuple[int, bool]:
    raw = text.strip().strip('"').replace("_", "")
    raw = raw.replace(" ", "")
    if not raw:
        return 0, True

    lower_raw = raw.lower()
    prefix_len = 2 if lower_raw.startswith("0x") else 1 if lower_raw.startswith(("h", "b")) else 0
    unknown = any(ch in lower_raw[prefix_len:] for ch in "xz?")
    clean = raw[:prefix_len] + re.sub(r"[xXzZ?]", "0", raw[prefix_len:])
    lower = clean.lower()

    if lower.startswith(("0x", "h")):
        token = lower[2:] if lower.startswith("0x") else lower[1:]
        return int(token or "0", 16), unknown
    if lower.startswith(("0b", "b")):
        token = lower[2:] if lower.startswith("0b") else lower[1:]
        return int(token or "0", 2), unknown
    if default_base == 16:
        return int(lower or "0", 16), unknown
    if default_base == 2:
        return int(lower or "0", 2), unknown
    if default_base == 10:
        return int(lower or "0", 10), unknown
    if re.fullmatch(r"[01]+", lower) and len(lower) > 1:
        return int(lower, 2), unknown
    return int(lower, 10), unknown


def find_header(rows: list[list[str]]) -> tuple[int, list[str]]:
    for idx, row in enumerate(rows):
        lowered = [cell.strip().lower() for cell in row]
        has_adc = any(("adc_data" in cell) or ("probe0" in cell) for cell in lowered)
        has_rx = any(("rx_lock" in cell) or ("probe4" in cell) for cell in lowered)
        if has_adc and has_rx:
            return idx, row
    raise ValueError(
        "Could not find a CSV header containing adc_data/probe0 and rx_lock/probe4"
    )


def choose_vector_column(
    header: list[str], signal_name: str, fallback_name: str, requested: str | None = None
) -> int | None:
    if requested:
        for idx, name in enumerate(header):
            if name.strip() == requested:
                return idx
        raise ValueError(f"Requested column not found: {requested}")

    candidates: list[tuple[int, int]] = []
    for idx, name in enumerate(header):
        lower = name.lower()
        if signal_name not in lower and fallback_name not in lower:
            continue
        if re.search(r"\[\d+\]\s*$", lower):
            continue
        score = 0
        if signal_name in lower:
            score += 10
        if fallback_name in lower:
            score += 1
        candidates.append((score, idx))
    if not candidates:
        return None
    return max(candidates)[1]


def find_bit_columns(
    header: list[str], signal_name: str, fallback_name: str
) -> dict[int, int]:
    found: dict[int, int] = {}
    for idx, name in enumerate(header):
        lower = name.lower()
        match = re.search(
            rf"(?:{re.escape(signal_name)}|{re.escape(fallback_name)})\[(\d+)\]\s*$",
            lower,
        )
        if match:
            found[int(match.group(1))] = idx
    return found


def is_radix_row(row: list[str]) -> bool:
    return bool(row) and row[0].strip().lower().startswith("radix")


def parse_radix_row(row: list[str]) -> dict[int, int]:
    bases: dict[int, int] = {}
    for idx, cell in enumerate(row):
        token = cell.strip().upper()
        if token == "HEX":
            bases[idx] = 16
        elif token in {"BIN", "BINARY"}:
            bases[idx] = 2
        elif token in {"UNSIGNED", "SIGNED", "DEC", "DECIMAL"}:
            bases[idx] = 10
    return bases


def read_rows(path: Path) -> tuple[list[str], dict[int, int], list[list[str]]]:
    with path.open("r", newline="", encoding="utf-8-sig") as fh:
        raw_rows = list(csv.reader(fh))
    header_idx, header = find_header(raw_rows)
    rows = raw_rows[header_idx + 1 :]
    radix_bases: dict[int, int] = {}
    if rows and is_radix_row(rows[0]):
        radix_bases = parse_radix_row(rows[0])
        rows = rows[1:]
    return header, radix_bases, rows


def iter_decoded(path: Path, adc_column: str | None = None) -> tuple[list[dict[str, int]], int]:
    header, radix_bases, rows = read_rows(path)
    signal_defs = {
        "adc_raw": ("adc_data", "probe0", 10),
        "dac_raw": ("dac_data", "probe1", 12),
        "symbol": ("rx_sym", "probe2", 2),
        "valid": ("rx_valid", "probe3", 1),
        "lock": ("rx_lock", "probe4", 1),
        "sync": ("rx_sync", "probe5", 1),
    }
    columns: dict[str, tuple[int | None, dict[int, int], int]] = {}
    for field, (signal_name, fallback_name, width) in signal_defs.items():
        requested = adc_column if field == "adc_raw" else None
        vector_idx = choose_vector_column(header, signal_name, fallback_name, requested)
        bit_columns = find_bit_columns(header, signal_name, fallback_name)
        if vector_idx is None and len(bit_columns) < width:
            raise ValueError(
                f"Could not find {signal_name}/{fallback_name} as a vector or {width} bit columns"
            )
        columns[field] = (vector_idx, bit_columns, width)

    unknown_count = 0
    decoded: list[dict[str, int]] = []

    for sample_idx, row in enumerate(rows):
        if not row or all(not cell.strip() for cell in row):
            continue
        item = {"sample": sample_idx}
        row_unknown = False
        for field, (vector_idx, bit_columns, width) in columns.items():
            value = 0
            unknown = False
            if vector_idx is not None:
                if vector_idx >= len(row):
                    unknown = True
                else:
                    value, unknown = parse_int_cell(
                        row[vector_idx], radix_bases.get(vector_idx)
                    )
            else:
                for bit_idx, col_idx in bit_columns.items():
                    if col_idx >= len(row):
                        unknown = True
                        continue
                    bit_value, bit_unknown = parse_int_cell(
                        row[col_idx], radix_bases.get(col_idx)
                    )
                    unknown |= bit_unknown
                    value |= (bit_value & 1) << bit_idx
            item[field] = value & ((1 << width) - 1)
            row_unknown |= unknown
        unknown_count += int(row_unknown)
        decoded.append(item)

    return decoded, unknown_count


def longest_true_run(values: Iterable[int]) -> int:
    best = 0
    cur = 0
    for value in values:
        if value:
            cur += 1
            best = max(best, cur)
        else:
            cur = 0
    return best


def count_by(values: Iterable[int]) -> dict[str, int]:
    counts: dict[str, int] = {}
    for value in values:
        key = str(value)
        counts[key] = counts.get(key, 0) + 1
    return counts


def entropy(values: list[int]) -> float:
    if not values:
        return 0.0
    counts = count_by(values)
    total = float(len(values))
    return -sum((count / total) * math.log2(count / total) for count in counts.values())


def transition_count(values: list[int]) -> int:
    if len(values) < 2:
        return 0
    return sum(1 for prev, cur in zip(values, values[1:]) if cur != prev)


def adc_spectrum_metrics(
    values: list[int],
    sample_rate_hz: float,
    band_center_hz: float,
    band_width_hz: float,
) -> dict[str, object]:
    if len(values) < 8:
        return {
            "adc_ac_rms": 0.0,
            "adc_spectrum_bin_hz": 0.0,
            "adc_spectrum_peak_bin": None,
            "adc_spectrum_peak_hz": None,
            "adc_spectrum_peak_power_ratio": 0.0,
            "adc_spectrum_band_center_hz": band_center_hz,
            "adc_spectrum_band_width_hz": band_width_hz,
            "adc_spectrum_band_power_ratio": 0.0,
            "adc_spectrum_band_peak_bin": None,
            "adc_spectrum_band_peak_hz": None,
        }

    mean_value = statistics.fmean(values)
    n = len(values)
    if n > 1:
        samples = [
            (value - mean_value) * (0.5 - (0.5 * math.cos((2.0 * math.pi * idx) / (n - 1))))
            for idx, value in enumerate(values)
        ]
    else:
        samples = [values[0] - mean_value]
    adc_ac_rms = math.sqrt(sum((value - mean_value) ** 2 for value in values) / n)
    bin_hz = sample_rate_hz / n
    band_half_width = max(0.0, band_width_hz / 2.0)
    band_lo = max(0.0, band_center_hz - band_half_width)
    band_hi = min(sample_rate_hz / 2.0, band_center_hz + band_half_width)

    total_power = 0.0
    peak_power = -1.0
    peak_bin: int | None = None
    band_power = 0.0
    band_peak_power = -1.0
    band_peak_bin: int | None = None

    for bin_idx in range(1, (n // 2) + 1):
        coeff = 2.0 * math.cos((2.0 * math.pi * bin_idx) / n)
        s_prev = 0.0
        s_prev2 = 0.0
        for sample in samples:
            s_cur = sample + (coeff * s_prev) - s_prev2
            s_prev2 = s_prev
            s_prev = s_cur
        power = (s_prev2 * s_prev2) + (s_prev * s_prev) - (coeff * s_prev * s_prev2)
        freq_hz = bin_idx * bin_hz
        total_power += power
        if power > peak_power:
            peak_power = power
            peak_bin = bin_idx
        if band_lo <= freq_hz <= band_hi:
            band_power += power
            if power > band_peak_power:
                band_peak_power = power
                band_peak_bin = bin_idx

    if total_power <= 0.0:
        peak_ratio = 0.0
        band_ratio = 0.0
    else:
        peak_ratio = max(0.0, peak_power) / total_power
        band_ratio = band_power / total_power

    return {
        "adc_ac_rms": adc_ac_rms,
        "adc_spectrum_bin_hz": bin_hz,
        "adc_spectrum_peak_bin": peak_bin,
        "adc_spectrum_peak_hz": (peak_bin * bin_hz) if peak_bin is not None else None,
        "adc_spectrum_peak_power_ratio": peak_ratio,
        "adc_spectrum_band_center_hz": band_center_hz,
        "adc_spectrum_band_width_hz": band_width_hz,
        "adc_spectrum_band_power_ratio": band_ratio,
        "adc_spectrum_band_peak_bin": band_peak_bin,
        "adc_spectrum_band_peak_hz": (band_peak_bin * bin_hz)
        if band_peak_bin is not None
        else None,
    }


def make_hints(
    *,
    unknown_count: int,
    adc_span: int,
    lock_ratio: float,
    valid_ratio: float,
    adc_band_power_ratio: float,
    valid_symbols: list[int],
    sync_count: int,
) -> list[str]:
    hints: list[str] = []
    if unknown_count:
        hints.append("CSV contains X/Z/? values; those bits were decoded as zero.")
    if adc_span < 8:
        hints.append("ADC span is very small; check the external source, ADC clock, and input bias.")
    elif adc_span > 950:
        hints.append("ADC span is near full scale; check for clipping at the ADC input.")
    if valid_ratio < 0.01:
        hints.append("Very few valid symbols were observed; confirm RX enable and ILA clock/probes.")
    if lock_ratio < 0.10:
        hints.append("Lock ratio is low; check carrier frequency, symbol rate, polarity, and input amplitude.")
    if adc_span >= 16 and adc_band_power_ratio < 0.08:
        hints.append("ADC activity is not concentrated near the expected carrier band; check source frequency.")
    if valid_symbols and len(set(valid_symbols)) < 2:
        hints.append("Valid symbols barely change; check whether the source is static or badly clipped.")
    if lock_ratio >= 0.80 and valid_symbols:
        hints.append("Lock and payload activity look plausible; run a BER-oriented check next.")
    if lock_ratio >= 0.50 and sync_count == 0:
        hints.append("No sync pulse fell inside this capture window; use a longer or repeated capture if needed.")
    return hints


def adc_input_state(adc_span: int, adc_band_power_ratio: float) -> str:
    if adc_span < ADC_INPUT_PRESENT_SPAN:
        return "too_small"
    if adc_span > 950:
        return "near_full_scale"
    if adc_band_power_ratio < ADC_INPUT_BAND_RATIO_HINT:
        return "active_outside_expected_band"
    return "active"


def rx_demod_state(lock_ratio: float, adc_state: str) -> str:
    if lock_ratio >= 0.50:
        return "locked"
    if adc_state == "too_small":
        return "waiting_for_adc_input"
    return "unlocked"


def summarize(
    items: list[dict[str, int]],
    unknown_count: int,
    sample_rate_hz: float = DEFAULT_SAMPLE_RATE_HZ,
    adc_band_center_hz: float = DEFAULT_ADC_BAND_CENTER_HZ,
    adc_band_width_hz: float = DEFAULT_ADC_BAND_WIDTH_HZ,
) -> dict[str, object]:
    if not items:
        return {"samples": 0, "unknown_rows": unknown_count}

    lock_values = [item["lock"] for item in items]
    valid_values = [item["valid"] for item in items]
    sync_values = [item["sync"] for item in items]
    locked = [item for item in items if item["lock"]]
    valid = [item for item in items if item["valid"]]
    first_lock = next((item["sample"] for item in items if item["lock"]), None)
    first_sync = next((item["sample"] for item in items if item["sync"]), None)

    adc_raw = [item["adc_raw"] for item in items]
    dac_raw = [item["dac_raw"] for item in items]
    valid_symbols = [item["symbol"] for item in valid]
    adc_spectrum = adc_spectrum_metrics(
        adc_raw,
        sample_rate_hz=sample_rate_hz,
        band_center_hz=adc_band_center_hz,
        band_width_hz=adc_band_width_hz,
    )
    adc_span = max(adc_raw) - min(adc_raw)
    lock_count = sum(lock_values)
    valid_count = sum(valid_values)
    sync_count = sum(sync_values)
    lock_ratio = lock_count / len(items)
    valid_ratio = valid_count / len(items)
    adc_state = adc_input_state(
        adc_span,
        float(adc_spectrum["adc_spectrum_band_power_ratio"]),
    )

    return {
        "samples": len(items),
        "unknown_rows": unknown_count,
        "lock_count": lock_count,
        "lock_ratio": lock_ratio,
        "valid_count": valid_count,
        "valid_ratio": valid_ratio,
        "lock_count_when_valid": sum(item["lock"] for item in valid),
        "lock_ratio_when_valid": (sum(item["lock"] for item in valid) / valid_count)
        if valid_count
        else 0.0,
        "first_lock_sample": first_lock,
        "longest_lock_run": longest_true_run(lock_values),
        "sync_count": sync_count,
        "sync_ratio": sync_count / len(items),
        "first_sync_sample": first_sync,
        "sample_rate_hz": sample_rate_hz,
        "symbol_counts_when_valid": count_by(valid_symbols),
        "symbol_entropy_when_valid_bits": entropy(valid_symbols),
        "symbol_transition_count_when_valid": transition_count(valid_symbols),
        "adc_raw_min": min(adc_raw),
        "adc_raw_max": max(adc_raw),
        "adc_raw_mean": statistics.fmean(adc_raw),
        "adc_raw_span": adc_span,
        "dac_raw_min": min(dac_raw),
        "dac_raw_max": max(dac_raw),
        "adc_input_present": adc_span >= ADC_INPUT_PRESENT_SPAN,
        "adc_input_state": adc_state,
        "rx_demod_state": rx_demod_state(lock_ratio, adc_state),
        **adc_spectrum,
        "locked_sample_count": len(locked),
        "hints": make_hints(
            unknown_count=unknown_count,
            adc_span=adc_span,
            lock_ratio=lock_ratio,
            valid_ratio=valid_ratio,
            adc_band_power_ratio=float(adc_spectrum["adc_spectrum_band_power_ratio"]),
            valid_symbols=valid_symbols,
            sync_count=sync_count,
        ),
    }


def write_decoded_csv(path: Path, items: list[dict[str, int]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fields = [
        "sample",
        "adc_raw",
        "dac_raw",
        "symbol",
        "lock",
        "valid",
        "sync",
    ]
    with path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fields)
        writer.writeheader()
        for item in items:
            writer.writerow({field: item[field] for field in fields})


def print_summary(summary: dict[str, object]) -> None:
    for key, value in summary.items():
        if isinstance(value, float):
            print(f"{key}: {value:.6g}")
        else:
            print(f"{key}: {value}")


def check_expectations(
    summary: dict[str, object],
    *,
    min_lock_ratio: float | None,
    min_valid_ratio: float | None,
    min_adc_span: int | None,
    min_sync_count: int | None,
    min_adc_ac_rms: float | None,
    min_adc_band_power_ratio: float | None,
    min_adc_peak_hz: float | None,
    max_adc_peak_hz: float | None,
) -> list[str]:
    failures: list[str] = []
    samples = int(summary.get("samples", 0))
    if samples <= 0:
        return ["No decoded samples were found."]

    lock_ratio = float(summary.get("lock_ratio", 0.0))
    valid_ratio = float(summary.get("valid_ratio", 0.0))
    adc_span = int(summary.get("adc_raw_span", 0))
    sync_count = int(summary.get("sync_count", 0))
    adc_ac_rms = float(summary.get("adc_ac_rms", 0.0))
    adc_band_power_ratio = float(summary.get("adc_spectrum_band_power_ratio", 0.0))
    adc_peak_hz_value = summary.get("adc_spectrum_peak_hz")
    adc_peak_hz = float(adc_peak_hz_value) if adc_peak_hz_value is not None else None
    if min_lock_ratio is not None and lock_ratio < min_lock_ratio:
        failures.append(f"lock_ratio {lock_ratio:.6g} < {min_lock_ratio:.6g}")
    if min_valid_ratio is not None and valid_ratio < min_valid_ratio:
        failures.append(f"valid_ratio {valid_ratio:.6g} < {min_valid_ratio:.6g}")
    if min_adc_span is not None and adc_span < min_adc_span:
        failures.append(f"adc_raw_span {adc_span} < {min_adc_span}")
    if min_sync_count is not None and sync_count < min_sync_count:
        failures.append(f"sync_count {sync_count} < {min_sync_count}")
    if min_adc_ac_rms is not None and adc_ac_rms < min_adc_ac_rms:
        failures.append(f"adc_ac_rms {adc_ac_rms:.6g} < {min_adc_ac_rms:.6g}")
    if (
        min_adc_band_power_ratio is not None
        and adc_band_power_ratio < min_adc_band_power_ratio
    ):
        failures.append(
            "adc_spectrum_band_power_ratio "
            f"{adc_band_power_ratio:.6g} < {min_adc_band_power_ratio:.6g}"
        )
    if min_adc_peak_hz is not None and (
        adc_peak_hz is None or adc_peak_hz < min_adc_peak_hz
    ):
        failures.append(
            f"adc_spectrum_peak_hz {adc_peak_hz} < {min_adc_peak_hz:.6g}"
        )
    if max_adc_peak_hz is not None and (
        adc_peak_hz is None or adc_peak_hz > max_adc_peak_hz
    ):
        failures.append(
            f"adc_spectrum_peak_hz {adc_peak_hz} > {max_adc_peak_hz:.6g}"
        )

    return failures


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Decode Vivado ILA CSV data for ADC and public RX result probes."
    )
    parser.add_argument("csv_file", type=Path, help="Vivado ILA CSV export")
    parser.add_argument(
        "--adc-column",
        help="Exact CSV column name for adc_data, if auto-detection is ambiguous",
    )
    parser.add_argument(
        "--decoded-csv",
        type=Path,
        help="Optional decoded per-sample CSV output",
    )
    parser.add_argument(
        "--summary-json",
        type=Path,
        help="Optional JSON summary output",
    )
    parser.add_argument(
        "--sample-rate-hz",
        type=float,
        default=DEFAULT_SAMPLE_RATE_HZ,
        help="ILA sample clock rate used for ADC spectral diagnostics",
    )
    parser.add_argument(
        "--adc-band-center-hz",
        type=float,
        default=DEFAULT_ADC_BAND_CENTER_HZ,
        help="Expected ADC input band center used for coarse spectral diagnostics",
    )
    parser.add_argument(
        "--adc-band-width-hz",
        type=float,
        default=DEFAULT_ADC_BAND_WIDTH_HZ,
        help="Expected ADC input band width used for coarse spectral diagnostics",
    )
    parser.add_argument(
        "--check-external-rx",
        action="store_true",
        help="Return nonzero if basic external-RX capture thresholds are not met",
    )
    parser.add_argument(
        "--min-lock-ratio",
        type=float,
        help="Minimum lock_ratio required for a passing check",
    )
    parser.add_argument(
        "--min-valid-ratio",
        type=float,
        help="Minimum valid_ratio required for a passing check",
    )
    parser.add_argument(
        "--min-adc-span",
        type=int,
        help="Minimum adc_raw_span required for a passing check",
    )
    parser.add_argument(
        "--min-sync-count",
        type=int,
        help="Minimum number of rx_sync pulses required for a passing check",
    )
    parser.add_argument(
        "--min-adc-ac-rms",
        type=float,
        help="Minimum ADC AC RMS required for a passing check",
    )
    parser.add_argument(
        "--min-adc-band-power-ratio",
        type=float,
        help="Minimum ADC spectrum power ratio inside the configured diagnostic band",
    )
    parser.add_argument(
        "--min-adc-peak-hz",
        type=float,
        help="Minimum allowed coarse ADC spectrum peak frequency",
    )
    parser.add_argument(
        "--max-adc-peak-hz",
        type=float,
        help="Maximum allowed coarse ADC spectrum peak frequency",
    )
    args = parser.parse_args()

    items, unknown_count = iter_decoded(args.csv_file, args.adc_column)
    summary = summarize(
        items,
        unknown_count,
        sample_rate_hz=args.sample_rate_hz,
        adc_band_center_hz=args.adc_band_center_hz,
        adc_band_width_hz=args.adc_band_width_hz,
    )

    min_lock_ratio = args.min_lock_ratio
    min_valid_ratio = args.min_valid_ratio
    min_adc_span = args.min_adc_span
    min_sync_count = args.min_sync_count
    min_adc_ac_rms = args.min_adc_ac_rms
    min_adc_band_power_ratio = args.min_adc_band_power_ratio
    min_adc_peak_hz = args.min_adc_peak_hz
    max_adc_peak_hz = args.max_adc_peak_hz
    if args.check_external_rx:
        if min_lock_ratio is None:
            min_lock_ratio = 0.50
        if min_valid_ratio is None:
            min_valid_ratio = 0.005
        if min_adc_span is None:
            min_adc_span = 16
    checks_requested = args.check_external_rx or any(
        value is not None
        for value in (
            min_lock_ratio,
            min_valid_ratio,
            min_adc_span,
            min_sync_count,
            min_adc_ac_rms,
            min_adc_band_power_ratio,
            min_adc_peak_hz,
            max_adc_peak_hz,
        )
    )
    check_failures = (
        check_expectations(
            summary,
            min_lock_ratio=min_lock_ratio,
            min_valid_ratio=min_valid_ratio,
            min_adc_span=min_adc_span,
            min_sync_count=min_sync_count,
            min_adc_ac_rms=min_adc_ac_rms,
            min_adc_band_power_ratio=min_adc_band_power_ratio,
            min_adc_peak_hz=min_adc_peak_hz,
            max_adc_peak_hz=max_adc_peak_hz,
        )
        if checks_requested
        else []
    )
    if checks_requested:
        summary["check_failures"] = check_failures

    print_summary(summary)

    if args.decoded_csv:
        write_decoded_csv(args.decoded_csv, items)
        print(f"decoded_csv: {args.decoded_csv}")
    if args.summary_json:
        args.summary_json.parent.mkdir(parents=True, exist_ok=True)
        args.summary_json.write_text(json.dumps(summary, indent=2), encoding="utf-8")
        print(f"summary_json: {args.summary_json}")

    if check_failures:
        print("check_result: FAIL")
        for failure in check_failures:
            print(f"check_failure: {failure}")
        return 2
    if checks_requested:
        print("check_result: PASS")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
