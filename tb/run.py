# SPDX-License-Identifier: Apache-2.0
"""pytest entry point: builds every testbench with Verilator and runs it."""
import fcntl
import os
import pathlib
import sys

import pytest
from cocotb_tools.check_results import get_results
from cocotb_tools.runner import get_runner

ROOT = pathlib.Path(__file__).parent.parent
sys.path[:0] = [str(ROOT), str(ROOT / "sw")]  # inherited by the simulation
RTL = [ROOT / f for f in (ROOT / "rtl/files.f").read_text().split()]
SIM = [ROOT / "sim/models/hbm_model.sv", ROOT / "sim/tb_pengine_axi_top.sv",
       ROOT / "sim/tb_pengine_pcie_top.sv"]

SMALL = dict(ROWS=8, COLS=8, DATA_W=128, ABUF_WORDS=256, WBUF_WORDS=512, ACC_ROWS=64)
WIDE = dict(ROWS=8, COLS=8, DATA_W=512, ABUF_WORDS=512, WBUF_WORDS=512, ACC_ROWS=128)
RECT = dict(ROWS=8, COLS=16, DATA_W=256, ABUF_WORDS=256, WBUF_WORDS=512, ACC_ROWS=64)
FULL = {}  # 32 x 32, 512 bit
# The configuration of flow/chip, simulated with the SRAM macros of the PDK
CHIP = dict(ROWS=8, COLS=8, DATA_W=128, ABUF_WORDS=1024, WBUF_WORDS=2048, ACC_ROWS=512)
PDK_ROOT = pathlib.Path(os.environ.get("PDK_ROOT", pathlib.Path.home() / ".ciel"))
MACROS = sorted((PDK_ROOT / "sky130A/libs.ref/sky130_sram_macros/verilog").glob("*kbyte_1rw1r_32x*.v"))

UNIT = [
    ("mac_dot", "mac_dot", {}, "tb.unit.test_mac_dot"),
    ("array_4x4", "systolic_array", dict(ROWS=4, COLS=4), "tb.unit.test_systolic_array"),
    ("array_8x12", "systolic_array", dict(ROWS=8, COLS=12), "tb.unit.test_systolic_array"),
    ("array_32x32", "systolic_array", {}, "tb.unit.test_systolic_array"),
    ("accum_wide_row", "accum_buffer", dict(COLS=32, BEAT_W=512), "tb.unit.test_accum_buffer"),
    ("accum_wide_beat", "accum_buffer", dict(COLS=4, BEAT_W=512), "tb.unit.test_accum_buffer"),
    ("ppu_8", "ppu", dict(COLS=8, LANES=8, WORD_W=64), "tb.unit.test_ppu"),
    ("ppu_32", "ppu", {}, "tb.unit.test_ppu"),
    ("dispatcher", "dispatcher", {}, "tb.unit.test_dispatcher"),
    ("hbm_model", "hbm_model", {}, "tb.unit.test_hbm_model"),
]
DATAPATH = "tb.integration.test_datapath"
INTEGRATION = [
    ("axi_8x8_128b", "tb_pengine_axi_top", SMALL, DATAPATH),
    ("axi_8x8_512b", "tb_pengine_axi_top", WIDE, DATAPATH),
    ("axi_8x16_256b", "tb_pengine_axi_top", RECT, DATAPATH),
    ("axi_32x32_512b", "tb_pengine_axi_top", FULL, DATAPATH),
    ("axi_stress", "tb_pengine_axi_top", WIDE, "tb.integration.test_axi_stress"),
    ("pcie_8x8", "tb_pengine_pcie_top", WIDE, DATAPATH),
    ("pcie_32x32", "tb_pengine_pcie_top", FULL, DATAPATH),
]
SYSTEM = [
    ("bench_axi", "tb_pengine_axi_top", FULL, "tb.system.test_benchmark"),
    ("bench_pcie", "tb_pengine_pcie_top", FULL, "tb.system.test_benchmark"),
    ("infer_axi", "tb_pengine_axi_top", FULL, "tb.system.test_inference"),
    ("infer_pcie", "tb_pengine_pcie_top", FULL, "tb.system.test_inference"),
]
CHIP_TESTS = [
    ("chip_datapath", "tb_pengine_axi_top", CHIP, DATAPATH),
    ("chip_infer", "tb_pengine_axi_top", CHIP, "tb.system.test_inference"),
]


def build(top, params, waves, macros=False):
    """Compiles one configuration. Tests with the same configuration share it."""
    key = "_".join([top, *(f"{k.lower()}{v}" for k, v in params.items())]
                   + ["macros"] * macros + ["waves"] * waves)
    out = ROOT / "sim_build" / key
    out.mkdir(parents=True, exist_ok=True)
    runner = get_runner("verilator")
    with open(out / ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        runner.build(
            sources=[ROOT / "sim/verilator.vlt", *(MACROS if macros else []), *RTL, *SIM],
            defines={"PENGINE_SKY130_SRAM": 1} if macros else {}, hdl_toplevel=top, parameters=params,
            build_dir=out, waves=waves, timescale=("1ns", "1ps"), log_file=out / "build.log",
            build_args=["-Wno-fatal", "-Wno-lint", "-Wno-SYNCASYNCNET", "--assert", "-O3",
                        *(["--timing"] if macros else []), "--x-assign", "unique", "--x-initial", "unique",
                        # many small files compile in parallel
                        "-j", os.environ.get("PENGINE_JOBS", "4"),
                        "--output-split", "5000", "--output-split-cfuncs", "500",
                        "-MAKEFLAGS", f"PYTHON3={sys.executable}"])
    return runner, out


def simulate(name, top, params, module, macros=False):
    waves = bool(int(os.environ.get("WAVES", "0")))
    runner, out = build(top, params, waves, macros)
    logs = ROOT / "sim_build/logs"
    logs.mkdir(exist_ok=True)
    results = runner.test(
        hdl_toplevel=top, test_module=module, build_dir=out, test_dir=logs, waves=waves,
        plusargs=["+verilator+rand+reset+2"], extra_env={"PENGINE_CLK_NS": "20"} if macros else {}, results_xml=str(logs / f"{name}.xml"),
        log_file=logs / f"{name}.log")
    total, failed = get_results(results)
    assert total and not failed, f"{failed} of {total} tests failed, see sim_build/logs/{name}.log"


@pytest.mark.parametrize("cfg", UNIT, ids=[c[0] for c in UNIT])
def test_unit(cfg):
    simulate(*cfg)


@pytest.mark.parametrize("cfg", INTEGRATION, ids=[c[0] for c in INTEGRATION])
def test_integration(cfg):
    simulate(*cfg)


@pytest.mark.parametrize("cfg", SYSTEM, ids=[c[0] for c in SYSTEM])
def test_system(cfg):
    simulate(*cfg)


@pytest.mark.skipif(not MACROS, reason="SKY130 SRAM models not found, set PDK_ROOT")
@pytest.mark.parametrize("cfg", CHIP_TESTS, ids=[c[0] for c in CHIP_TESTS])
def test_chip(cfg):
    simulate(*cfg, macros=True)
