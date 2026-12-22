#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes conservative timing models of the OpenRAM macros to flow/build/sram.

The PDK only ships a typical corner at 25 C with an analytical access time of
0.4 ns. The one sister macro (sram_1rw1r_32_256_8_sky130) that was characterised
at 100 C needs 5.9 ns there. The models written here use:

    corner            access    setup / hold
    ss_100C_1v60       6.0 ns    1.0 / 0.5 ns
    tt_025C_1v80       3.0 ns    0.5 / 0.3 ns
    ff_n40C_1v95       PDK       0.3 / 0.3 ns     (early data is the hard case)

These are margins and not a characterisation.
"""
import pathlib
import re
import sys

MACROS = ("sky130_sram_2kbyte_1rw1r_32x512_8", "sky130_sram_1kbyte_1rw1r_32x256_8")
CORNERS = {"ss_100C_1v60": (6.0, 1.0, 0.5), "tt_025C_1v80": (3.0, 0.5, 0.3),
           "ff_n40C_1v95": (None, 0.3, 0.3)}
NUM = re.compile(r"-?\d+\.\d+")


def convert(text, access, setup, hold):
    out, kind, table = [], None, None
    for line in text.splitlines():
        if m := re.search(r'timing_type\s*:\s*"?(\w+)', line):
            kind = m[1]
        if m := re.search(r"\b(cell_rise|cell_fall|rise_transition|fall_transition|"
                          r"rise_constraint|fall_constraint)\b", line):
            table = m[1]
        elif re.search(r"\b(internal_power|rise_power|fall_power|min_pulse_width|minimum_period)\b", line):
            kind = None
        if NUM.search(line) and ("values" in line or line.strip().startswith('"')):
            if kind == "falling_edge" and table.startswith("cell") and access:
                line = NUM.sub(lambda m: f"{float(m[0]) - 0.4 + access:.3f}", line)
            elif kind == "falling_edge" and table and "transition" in table and access:
                line = NUM.sub(lambda m: f"{float(m[0]) + 0.2:.3f}", line)
            elif kind == "setup_rising":
                line = NUM.sub(f"{setup:.3f}", line)
            elif kind == "hold_rising":
                line = NUM.sub(f"{hold:.3f}", line)
        out.append(line)
    return "\n".join(out) + "\n"


def write(pdk, out):
    out.mkdir(parents=True, exist_ok=True)
    for m in MACROS:
        src = (pdk / f"libs.ref/sky130_sram_macros/lib/{m}_TT_1p8V_25C.lib").read_text()
        for corner, values in CORNERS.items():
            (out / f"{m}__{corner}.lib").write_text(convert(src, *values))


if __name__ == "__main__":
    write(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
