#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Logic synthesis area of complete configurations on sky130_fd_sc_hd.

Replicated blocks (PE tile, requantiser lane) are synthesised once and weighted
with their instance count; SRAMs are black boxes that are mapped to 2 KiB
OpenRAM macros by arithmetic. All jobs run in parallel.

    flow/synth/area.py            -> docs/results/synthesis.json
"""
import json
import os
import pathlib
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[2]
PDK = pathlib.Path(os.environ.get("PDK_ROOT", pathlib.Path.home() / ".ciel")) / "sky130A"
SC = PDK / "libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
NO_SYNTH = PDK / "libs.tech/openlane/sky130_fd_sc_hd/no_synth.cells"
MACRO_KIB, MACRO_MM2 = 2, 0.68310 * 0.41654
BLOCKS = {"pe_tile": "array", "ppu_lane": "ppu"}

CONFIGS = {
    "8x8": dict(ROWS=8, COLS=8, DATA_W=128, ABUF_WORDS=1024, WBUF_WORDS=2048, ACC_ROWS=256),
    "16x16": dict(ROWS=16, COLS=16, DATA_W=256, ABUF_WORDS=1024, WBUF_WORDS=2048, ACC_ROWS=256),
    "32x32": {},
}


def yosys(name, top, params, blackbox=()):
    out = ROOT / "flow/build" / name
    out.mkdir(parents=True, exist_ok=True)
    g = " ".join(f"-G {k}={v}" for k, v in params.items())
    bb = " ".join(f"--blackboxed-module {b}" for b in blackbox)
    dont = " ".join(f"-dont_use {c}" for c in NO_SYNTH.read_text().split())
    (out / "synth.ys").write_text(f"""
read_slang --keep-hierarchy --empty-blackboxes {bb} --top {top} -DSYNTHESIS -DPENGINE_SRAM_BBOX {g} -f rtl/files.f
synth -top {top}
dfflibmap {dont} -liberty {SC}
abc {dont} -liberty {SC}
opt_clean
tee -q -o {out}/stat.json stat -json -liberty {SC}
""")
    subprocess.run(["yosys", "-q", "-m", "slang", "-l", out / "yosys.log", out / "synth.ys"],
                   cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
    return json.loads((out / "stat.json").read_text())["modules"]


def group(module):
    """Maps an instance path to a line of the report."""
    path = module.split("$", 1)[-1]
    for key, label in (("u_ppu", "ppu"), ("u_array", "array"), ("u_acc", "accumulator"),
                       ("u_abuf", "buffers"), ("u_wbuf", "buffers"), ("u_load", "dma"),
                       ("u_store", "dma")):
        if key in path:
            return label
    return "control"


def cell_areas():
    areas, cell = {}, None
    for line in SC.read_text().splitlines():
        if m := re.match(r'\s*cell\s*\(\s*"?(\w+)"?\s*\)', line):
            cell = m[1]
        elif cell not in areas and (m := re.match(r"\s*area\s*:\s*([\d.]+)", line)):
            areas[cell] = float(m[1])
    return areas


CELL_AREA = cell_areas()


def totals(modules):
    """Sums the leaf cells. The area field of yosys includes sub-modules and
    would count them once per hierarchy level."""
    area = cells = 0
    for m in modules.values():
        for cell, n in m["num_cells_by_type"].items():
            if cell.startswith("sky130_fd_sc_hd__"):
                area += n * CELL_AREA[cell]  # fails loudly for unknown cells
                cells += n
    return area, cells


def main():
    jobs = {b: (f"blk_{b}", b, {}) for b in BLOCKS}
    jobs |= {c: (f"top_{c}", "pengine_axi_top", p, tuple(BLOCKS)) for c, p in CONFIGS.items()}
    with ThreadPoolExecutor(len(jobs)) as pool:
        res = dict(zip(jobs, pool.map(lambda j: yosys(*j), jobs.values())))

    blocks = {b: totals(res[b]) for b in BLOCKS}
    for b, (a, _) in blocks.items():  # cross-check with the top module of yosys
        assert abs(a / res[b][f"\\{b}"]["area"] - 1) < 1e-3, f"area mismatch in {b}"
    report = {"blocks": {b: dict(area_um2=round(a), cells=n) for b, (a, n) in blocks.items()},
              "configs": {}}
    for name, p in CONFIGS.items():
        rows, cols = p.get("ROWS", 32), p.get("COLS", 32)
        area, cells = {}, 0
        for mod, m in res[name].items():
            a, n = totals({mod: m})
            area[group(mod)] = area.get(group(mod), 0) + a
            cells += n
        for blk, count in (("pe_tile", rows * cols // 16), ("ppu_lane", cols)):
            area[BLOCKS[blk]] += blocks[blk][0] * count
            cells += blocks[blk][1] * count
        kib = (rows * p.get("ABUF_WORDS", 1024) + cols * p.get("WBUF_WORDS", 2048)
               + 4 * cols * p.get("ACC_ROWS", 256)) / 1024
        report["configs"][name] = dict(
            area_mm2={k: round(v / 1e6, 4) for k, v in sorted(area.items())},
            logic_mm2=round(sum(area.values()) / 1e6, 3), cells=cells, sram_kib=kib)
    out = ROOT / "docs/results/synthesis.json"
    out.write_text(json.dumps(report, indent=2) + "\n")
    print(out.read_text())


if __name__ == "__main__":
    main()
