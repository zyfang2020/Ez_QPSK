#!/usr/bin/env python3
"""Unpack signed I/Q and valid flags from a QPSK waveform ILA CSV."""

import argparse
import csv
import re
from pathlib import Path

from decode_rx_demod_ila import parse_int_cell, read_rows


IQ_WIDTHS = {"ddc": 18, "rrc": 20, "agc": 18, "timing": 18, "carrier": 18}
RX_STATUS = {"sliced_symbol": (0, 2), "sliced_valid": (2, 1), "signal_present": (3, 1),
             "carrier_tracking": (4, 1), "timing_tracking": (5, 1),
             "carrier_lock": (6, 1), "timing_lock": (7, 1)}
BER_STATUS = {"ber_data": (0, 1), "ber_sck": (1, 1), "ber_nss": (2, 1),
              "ber_frame_start": (3, 1), "ber_frame_dropped": (4, 1)}


def field(value: int, shift: int, width: int) -> int:
    return (value >> shift) & ((1 << width) - 1)


def signed(value: int, width: int) -> int:
    sign_bit = 1 << (width - 1)
    return (field(value, 0, width) ^ sign_bit) - sign_bit


def iq_fields(prefix: str, value: int, width: int) -> dict[str, int]:
    return {
        f"{prefix}_valid": field(value, 2 * width, 1),
        f"{prefix}_i": signed(value >> width, width),
        f"{prefix}_q": signed(value, width),
    }


def column(header: list[str], name: str) -> int | None:
    pattern = re.compile(rf"(?:^|[/_]){name}(?:\[\d+:\d+\])?$")
    return next((index for index, title in enumerate(header) if pattern.search(title.strip())), None)


def unpack_file(raw_csv: Path, out_csv: Path) -> None:
    if raw_csv.resolve() == out_csv.resolve():
        raise ValueError("Choose an output path different from the raw capture")
    header, radices, rows = read_rows(raw_csv)
    stages = {stage: column(header, f"observe_{stage}") for stage in IQ_WIDTHS}
    tx_col = column(header, "observe_tx")
    if tx_col is None and not any(index is not None for index in stages.values()):
        raise ValueError("CSV has no observe_* buses. Capture using the waveform bitstream and its LTX.")

    freq_col = column(header, "observe_frequency_word")
    rx_status_col = column(header, "observe_rx_status")
    ber_col = column(header, "observe_ber")
    raw_columns = {name: column(header, probe) for name, probe in {
        "adc_code": "adc_data(?:_0_1)?", "dac_code": "dac_data", "rx_symbol": "rx_sym",
        "rx_valid": "rx_valid", "rx_lock": "rx_lock", "rx_sync": "rx_sync",
    }.items()}

    decoded_rows = []
    for row in rows:
        if not row or not row[0].strip():
            continue

        def value(index: int) -> int:
            sample, unknown = parse_int_cell(row[index], radices.get(index, 16))
            if unknown:
                raise ValueError(f"Unknown sample at row {row[0]}, probe {header[index]}")
            return sample

        item = {"time_us": int(row[0]) / 100}
        for name, index in raw_columns.items():
            if index is not None:
                item[name] = value(index)
        if tx_col is not None:
            tx = value(tx_col)
            item.update(tx_symbol_valid=field(tx, 52, 1), tx_symbol=field(tx, 50, 2))
            item.update(iq_fields("tx_mapper", tx >> 25, 12))
            item.update(iq_fields("tx_shaper", tx, 12))
        for stage, index in stages.items():
            if index is not None:
                item.update(iq_fields(stage, value(index), IQ_WIDTHS[stage]))
        if freq_col is not None:
            frequency_word = signed(value(freq_col), 32)
            item.update(frequency_word=frequency_word, frequency_est_hz=frequency_word * 2e6 / 2**32)
        for index, status_fields in ((rx_status_col, RX_STATUS), (ber_col, BER_STATUS)):
            if index is not None:
                status = value(index)
                item.update({name: field(status, shift, width)
                             for name, (shift, width) in status_fields.items()})
        decoded_rows.append(item)

    if not decoded_rows:
        raise ValueError("No samples found in waveform capture")
    out_csv.parent.mkdir(parents=True, exist_ok=True)
    with out_csv.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(decoded_rows[0]))
        writer.writeheader()
        writer.writerows(decoded_rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path, help="Raw ILA waveform CSV")
    parser.add_argument("--out", type=Path, required=True, help="Decoded waveform CSV")
    args = parser.parse_args()
    try:
        unpack_file(args.capture, args.out)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")
