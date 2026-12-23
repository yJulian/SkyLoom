#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""ECO diodes for the antenna violations of a routed chip.

    eco_diodes.py <antenna report> <pins> <out.json>

The report comes from `check_antennas -report_file`, the pin file from antenna_pins.tcl
(instance, pin, master, x, y). A diode adds its gate area to the net and raises the limit,
so most pins need one. Diodes are placed at the pin, legalisation moves them aside.
"""
import json
import os
import pathlib
import re
import sys

LEF = pathlib.Path(os.environ.get("PDK_ROOT", pathlib.Path.home() / ".ciel")) / \
    "sky130A/libs.ref/sky130_fd_sc_hd/lef/sky130_fd_sc_hd.lef"
DIODE, MARGIN = 0.4347, 0.85            # um2, share of the limit that may be used


def gate_areas():
    areas = {}
    for cell in re.finditer(r"MACRO (\S+)\n(.*?)END \1\n", LEF.read_text(), re.S):
        for pin in re.finditer(r"  PIN (\S+)\n(.*?)  END \1\n", cell[2], re.S):
            if area := re.search(r"ANTENNAGATEAREA +([\d.]+)", pin[2]):
                areas[cell[1], pin[1]] = float(area[1])
    return areas


def violations(report):
    """Worst metal ratio of every violating pin."""
    worst, pin, layer, ratio = {}, None, "", 0.0
    for line in open(report):
        if m := re.match(r"\s+Pin:\s+(\S+) ", line):
            pin = m[1]
        elif m := re.match(r"\s+Layer: (\S+)", line):
            layer = m[1]
        elif m := re.search(r"area ratio:\s+([\d.]+)", line):
            ratio = float(m[1])
        elif "VIOLATED" in line:
            worst[pin] = max(worst.get(pin, 0), 0 if "via" in layer else ratio)
    return worst


def main(report, pins, out):
    areas, worst, eco = gate_areas(), violations(report), []
    for line in open(pins):
        inst, pin, master, x, y = line.split()[:5]
        gate, ratio = areas.get((master, pin), 0.126), worst[f"{inst}/{pin}"]
        n = 1
        while ratio * gate / (gate + n * DIODE) > MARGIN * (2600 + 400 * n * DIODE):
            n += 1
        eco += [{"target": f"{inst}/{pin}".replace("\\", ""), "placement": [float(x), float(y)]}] * n
    pathlib.Path(out).write_text("[\n" + ",\n".join(map(json.dumps, eco)) + "\n]\n")
    print(f"{len(worst)} pins, {len(eco)} diodes")


main(*sys.argv[1:4])
