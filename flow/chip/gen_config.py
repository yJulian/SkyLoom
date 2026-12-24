#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes the LibreLane configuration of the complete 8 x 8 accelerator with AXI
host interface: 4 hardened PE tiles, 28 OpenRAM macros (40 KiB) and all logic.

Floorplan: memories at the top, bottom and left, tiles and logic in between. The
right side stays open for the AXI pins: wires cannot cross the macros below met5.
Every row of macros keeps a channel to both of its pin edges.
"""
import json
import pathlib

import sram_lib

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PDK = pathlib.Path(json.loads((ROOT / "flow/pe_tile/runs/signoff/resolved.json").read_text())["PDK_ROOT"]) / "sky130A"
TILE = "../pe_tile/runs/signoff/final"
R2K, R1K = sram_lib.MACROS
PARAMS = dict(ROWS=8, COLS=8, DATA_W=128, ABUF_WORDS=1024, WBUF_WORDS=2048, ACC_ROWS=512)
SIZE = {R2K: (683.1, 416.54), R1K: (479.78, 397.5), "pe_tile": (480.0, 480.0)}
DIE = 3700
EDGE, CHANNEL = 100, 100

sram_lib.write(PDK, ROOT / "flow/build/sram")


def snap(value, pitch):
    return round(round(value / pitch) * pitch, 3)


def path(buf, ch, d, w, kind):
    return f"u_core.{buf}.g_ch[{ch}].u_sram.g_d[{d}].g_w[{w}].{kind}.u_macro"


abuf = [(R2K, path("u_abuf", c, 0, w, "g_2k")) for c in range(2) for w in range(2)]
wbuf = [(R2K, path("u_wbuf", c, d, w, "g_2k")) for d in range(2) for c in range(2) for w in range(2)]
acc = [(R1K, path(f"u_acc.g_bank[{b}].u_bank", c, 0, w, "g_1k"))
       for b in range(2) for c in range(2) for w in range(4)]

instances = {R2K: {}, R1K: {}, "pe_tile": {}}


def put(macro, name, x, y):
    instances[macro][name] = dict(location=[snap(x, 0.46), snap(y, 0.68)], orientation="N")


def row(items, y):
    """Spreads macros over the full width, bottom edges at y."""
    gap = (DIE - 2 * EDGE - sum(SIZE[m][0] for m, _ in items)) / (len(items) - 1)
    x = EDGE
    for m, name in items:
        put(m, name, x, y)
        x += SIZE[m][0] + gap


h2, h1 = SIZE[R2K][1], SIZE[R1K][1]
row(acc[0:6], EDGE)
row(acc[6:12], EDGE + h1 + CHANNEL)
row([*wbuf[0:2], acc[14], *wbuf[2:4]], DIE - EDGE - h2)
row([*wbuf[4:6], acc[15], *wbuf[6:8]], DIE - EDGE - 2 * h2 - CHANNEL)
bottom = EDGE + 2 * (h1 + CHANNEL)       # free area in the middle
top = DIE - EDGE - 2 * (h2 + CHANNEL)
for k, column in enumerate(([acc[12], *abuf[0:2]], [acc[13], *abuf[2:4]])):
    x, y = EDGE + k * (SIZE[R2K][0] + CHANNEL), bottom
    for m, name in column:
        put(m, name, x + SIZE[R2K][0] - SIZE[m][0], y)
        y += SIZE[m][1] + (top - bottom - h1 - 2 * h2) / 2
# The lanes between the tiles carry their inner pins and all crossing nets: 60 um were too
# narrow, global routing never got rid of the overflow there.
pitch_x, pitch_y, tiles_x = 720, 660, EDGE + 2 * (SIZE[R2K][0] + CHANNEL) + 180
for r in range(2):
    for c in range(2):
        put("pe_tile", f"u_core.u_array.g_tr[{r}].g_tc[{c}].u_tile", tiles_x + c * pitch_x,
            (bottom + top) / 2 - (pitch_y + 480) / 2 + (1 - r) * pitch_y)

# Wire load for all estimates before the extraction, fitted per layer to the extracted chip
# (median error 1 to 2 %). The default from the tech LEF ignores coupling and is 2.3 times too
# low, so every repair step believed in wires that were far too light. pF/um and kohm/um.
RC_FIT = {"min": ((0.171, 0.146, 0.205, 0.171, 0.270), (0.769, 0.763, 0.139, 0.130, 0.018)),
          "nom": ((0.194, 0.160, 0.234, 0.184, 0.280), (0.970, 0.943, 0.209, 0.190, 0.040)),
          "max": ((0.201, 0.182, 0.242, 0.194, 0.300), (1.314, 1.205, 0.307, 0.264, 0.072))}
LAYERS_RC = {f"{x}_*": {f"met{k + 1}": {"cap": round(cap[k] / 1000, 7), "res": round(res[k] / 1000, 7)}
                        for k in range(5)} for x, (cap, res) in RC_FIT.items()}

corners = ("ss_100C_1v60", "tt_025C_1v80", "ff_n40C_1v95")
sram = PDK / "libs.ref/sky130_sram_macros"
macros = {m: dict(gds=[str(sram / f"gds/{m}.gds")], lef=[str(sram / f"lef/{m}.lef")],
                  vh=[f"dir::shells/{m}.v"],
                  lib={f"*_{c}": [f"dir::../build/sram/{m}__{c}.lib"] for c in corners},
                  instances=instances[m]) for m in (R2K, R1K)}
macros["pe_tile"] = dict(
    gds=[f"dir::{TILE}/gds/pe_tile.gds"], lef=[f"dir::{TILE}/lef/pe_tile.lef"],
    nl=[f"dir::{TILE}/nl/pe_tile.nl.v"],
    lib={f"*_{c}": [f"dir::{TILE}/lib/nom_{c}/pe_tile__nom_{c}.lib"] for c in corners},
    spef={f"{x}_*": [f"dir::{TILE}/spef/{x}/pe_tile.{x}.spef"] for x in ("min", "nom", "max")},
    instances=instances["pe_tile"])

skip = ("core/mac_dot", "core/pe.sv", "core/pe_tile", "pcie")
rtl = [f for f in (ROOT / "rtl/files.f").read_text().split() if not any(s in f for s in skip)]
config = {
    "meta": {"version": 2, "flow": "Classic"},
    "DESIGN_NAME": "pengine_axi_top",
    "VERILOG_FILES": [f"dir::../../{f}" for f in rtl],
    "VERILOG_DEFINES": ["SYNTHESIS", "PENGINE_TILE_MACRO", "PENGINE_SKY130_SRAM"],
    "SYNTH_PARAMETERS": [f"{k}={v}" for k, v in PARAMS.items()],
    "USE_SLANG": True,
    "CLOCK_PORT": "clk",
    "CLOCK_PERIOD": 22,
    "PNR_SDC_FILE": "dir::chip.sdc",
    "SIGNOFF_SDC_FILE": "dir::chip.sdc",
    "EXTRA_EXCLUDED_CELLS": ["sky130_fd_sc_hd__clkdlybuf*", "sky130_fd_sc_hd__dly*", "sky130_fd_sc_hd__buf_1"],
    "MACROS": macros,
    "FP_SIZING": "absolute",
    "DIE_AREA": [0, 0, DIE, DIE],
    "PL_TARGET_DENSITY_PCT": 45,
    "IO_PIN_ORDER_CFG": "dir::pins.cfg",
    "FP_MACRO_HORIZONTAL_HALO": 10,
    "FP_MACRO_VERTICAL_HALO": 10,
    "PDN_MACRO_CONNECTIONS": [".*u_tile VPWR VGND VPWR VGND", ".*u_macro VPWR VGND vccd1 vssd1"],
    "SYNTH_CLK_DRIVING_CELL": "sky130_fd_sc_hd__clkbuf_16/X",
    "CTS_CLK_BUFFERS": ["sky130_fd_sc_hd__clkbuf_16", "sky130_fd_sc_hd__clkbuf_8"],
    "CTS_CLK_MAX_WIRE_LENGTH": 600,
    "CTS_SINK_CLUSTERING_SIZE": 16,
    "CTS_SINK_CLUSTERING_MAX_DIAMETER": 60,
    "CTS_OBSTRUCTION_AWARE": True,
    "PL_RESIZER_HOLD_SLACK_MARGIN": 0.15,
    # The router avoids the last overflow with detours of several mm, which ruins the timing.
    # No margin and few iterations keep the wires short; the detailed router copes with the
    # small rest of overflow.
    "GRT_ADJUSTMENT": 0.0,
    "GRT_ALLOW_CONGESTION": True,
    "GRT_OVERFLOW_ITERS": 10,
    # Diodes from the global router crash OpenROAD (GRT-0183), and the repair loop of the
    # detailed router reroutes the whole chip and does not converge. So: jumpers only,
    # the rest is fixed with eco_diodes.py.
    "GRT_ANTENNA_REPAIR_JUMPER_ONLY": True,
    "DRT_ANTENNA_REPAIR_ITERS": 0,
    "LAYERS_RC": LAYERS_RC,
    "RUN_POST_GRT_RESIZER_TIMING": True,
    "GRT_RESIZER_HOLD_SLACK_MARGIN": 0.15,
    "GRT_RESIZER_FIX_HOLD_FIRST": True,
    # Without this no hold buffer is inserted anywhere once the worst setup slack is below the
    # margin, not even in shift registers with 20 ns to spare. Setup is repaired afterwards.
    "GRT_RESIZER_ALLOW_SETUP_VIOS": True,
    "STA_MACRO_PRIORITIZE_NL": False,
    "RUN_LINTER": False,
    # The stream of magic has stray top cells from the SRAMs, which stops the KLayout DRC. XOR
    # proves that both streams are identical.
    "PRIMARY_GDSII_STREAMOUT_TOOL": "klayout",
    "RUN_MAGIC_DRC": False,  # the macros are abstract in magic, KLayout checks the full GDS
}


def check():
    """No overlaps, everything inside the die."""
    boxes = [(n, *i["location"], *SIZE[m]) for m, d in instances.items() for n, i in d.items()]
    assert len(boxes) == 32
    for k, (n, x, y, w, h) in enumerate(boxes):
        assert x >= 50 and y >= 50 and x + w <= DIE - 50 and y + h <= DIE - 50, n
        for n2, x2, y2, w2, h2_ in boxes[:k]:
            gap = max(x2 - x - w, x - x2 - w2, y2 - y - h, y - y2 - h2_)
            assert gap >= 40, (n, n2, gap)


check()
(HERE / "config.json").write_text(json.dumps(config, indent=2) + "\n")
print(f"middle area {bottom:.0f} .. {top:.0f} um")
