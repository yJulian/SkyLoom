#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes the LibreLane configuration that assembles a systolic array from
hardened PE tiles.

    flow/array/gen_config.py [ROWS] [COLS]     (default 32 32)
"""
import json
import os
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROWS, COLS = (int(v) for v in (sys.argv[1:3] or (32, 32)))
TAG = os.environ.get("TILE_TAG", "signoff")
FINAL = HERE.parent / f"pe_tile/runs/{TAG}/final"
CHANNEL = 40   # between tiles [um]
RING = 260     # space for skew and deskew registers [um]
T = "pe_tile"

w, h = map(float, re.search(r"SIZE ([\d.]+) BY ([\d.]+)", (FINAL / f"lef/{T}.lef").read_text()).groups())
nr, nc = ROWS // 4, COLS // 4


def snap(value, pitch):
    return round(round(value / pitch) * pitch, 3)


# The pins of the tiles have to sit on the routing tracks of the array: wires that
# meet them off track leave notches that violate the metal spacing.
MET2, MET3 = 0.46, 0.68
x0, y0 = snap(RING, MET2), snap(RING, MET3)
dx, dy = snap(w + CHANNEL, MET2), snap(h + CHANNEL, MET3)
width = 2 * RING + (nc - 1) * dx + w
height = 2 * RING + (nr - 1) * dy + h


def ref(path):
    return f"dir::../pe_tile/runs/{TAG}/final/{path}"


corners = ("ss_100C_1v60", "tt_025C_1v80", "ff_n40C_1v95")
macro = dict(
    gds=[ref(f"gds/{T}.gds")], lef=[ref(f"lef/{T}.lef")], nl=[ref(f"nl/{T}.nl.v")],
    lib={f"*_{c}": [ref(f"lib/nom_{c}/{T}__nom_{c}.lib")] for c in corners},
    spef={f"{x}_*": [ref(f"spef/{x}/{T}.{x}.spef")] for x in ("min", "nom", "max")},
    # row 0 is at the top: weights and partial sums run north -> south
    instances={f"g_tr[{r}].g_tc[{c}].u_tile": dict(
        location=[round(x0 + c * dx, 3), round(y0 + (nr - 1 - r) * dy, 3)],
        orientation="N") for r in range(nr) for c in range(nc)})

config = {
    "meta": {"version": 2, "flow": "Classic"},
    "DESIGN_NAME": "systolic_array",
    "VERILOG_FILES": [f"dir::../../rtl/{f}" for f in (
        "pkg/pengine_pkg.sv", "common/delay_line.sv", "core/systolic_array.sv")],
    "VERILOG_DEFINES": ["SYNTHESIS", "PENGINE_TILE_MACRO"],
    "SYNTH_PARAMETERS": [f"ROWS={ROWS}", f"COLS={COLS}"],
    "USE_SLANG": True,
    "CLOCK_PORT": "clk_i",
    "CLOCK_PERIOD": 16,
    "MACROS": {T: macro},
    "FP_SIZING": "absolute",
    "DIE_AREA": [0, 0, round(width, 2), round(height, 2)],
    "PL_TARGET_DENSITY_PCT": 30,
    "FP_MACRO_HORIZONTAL_HALO": 5,
    "FP_MACRO_VERTICAL_HALO": 5,
    "PDN_MACRO_CONNECTIONS": [".*u_tile VPWR VGND VPWR VGND"],
    "PNR_SDC_FILE": "dir::array.sdc",
    "SIGNOFF_SDC_FILE": "dir::array.sdc",
    # the clock crosses more than 4 mm: strong buffers and short segments
    "SYNTH_CLK_DRIVING_CELL": "sky130_fd_sc_hd__clkbuf_16/X",
    "CTS_CLK_BUFFERS": ["sky130_fd_sc_hd__clkbuf_16", "sky130_fd_sc_hd__clkbuf_8"],
    "CTS_CLK_MAX_WIRE_LENGTH": 600,
    "CTS_SINK_CLUSTERING_SIZE": 16,
    "CTS_SINK_CLUSTERING_MAX_DIAMETER": 60,
    "CTS_OBSTRUCTION_AWARE": True,
    "PL_RESIZER_HOLD_SLACK_MARGIN": 0.3,
    # second repair with the global routes; the margin covers the detours of
    # clock and data around the macros
    "RUN_POST_GRT_RESIZER_TIMING": True,
    "GRT_RESIZER_HOLD_SLACK_MARGIN": 0.4,
    "GRT_RESIZER_FIX_HOLD_FIRST": True,
    # time the tiles with their LIB models instead of 64 extracted netlists
    "STA_MACRO_PRIORITIZE_NL": False,
    "RUN_LINTER": False,
    # the tiles are verified on their own; magic DRC of the full array is slow
    "RUN_MAGIC_DRC": False,
}
# Registers that still violate hold after routing: delay cells per data pin.
# The instance names belong to exactly this configuration.
eco = HERE / f"eco_hold_{ROWS}x{COLS}.json"
if eco.exists():
    config["meta"]["substituting_steps"] = {"+OpenROAD.ResizerTimingPostGRT": "Odb.InsertECOBuffers"}
    config["INSERT_ECO_BUFFERS"] = [
        {"target": pin, "buffer": "sky130_fd_sc_hd__dlygate4sd3_1"}
        for pin, n in json.loads(eco.read_text()).items() for _ in range(n)]
(HERE / "config.json").write_text(json.dumps(config, indent=2) + "\n")
print(f"{nr * nc} tiles, die {width:.0f} x {height:.0f} um")
