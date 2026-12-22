# SPDX-License-Identifier: Apache-2.0
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from tb.common.util import pack, rng, start, unpack


async def init(dut):
    for s in ("res_valid_i", "res_acc_i", "res_shl4_i", "res_bias_i", "ld_valid_i", "st_req_i", "st_is_beat_i"):
        getattr(dut, s).value = 0
    await start(dut)


async def write_rows(dut, base, rows, acc=0, shl4=0):
    for i, row in enumerate(rows):
        dut.res_valid_i.value, dut.res_addr_i.value = 1, base + i
        dut.res_acc_i.value, dut.res_shl4_i.value = acc, shl4
        dut.res_data_i.value = pack(row, 24)
        await RisingEdge(dut.clk_i)
    dut.res_valid_i.value = 0


async def read(dut, addr, beat=0):
    dut.st_req_i.value, dut.st_addr_i.value, dut.st_is_beat_i.value = 1, addr, beat
    while True:
        await FallingEdge(dut.clk_i)
        if int(dut.st_gnt_o.value):
            break
    await RisingEdge(dut.clk_i)
    dut.st_req_i.value = 0
    while True:
        await FallingEdge(dut.clk_i)
        if int(dut.st_valid_o.value):
            return dut.st_beat_o.value if beat else dut.st_row_o.value


@cocotb.test()
async def accumulate_and_shift(dut):
    await init(dut)
    cols, r = len(dut.res_data_i) // 24, rng()
    x = r.integers(-2**22, 2**22, (3, 8, cols))
    await write_rows(dut, 4, x[0])
    await write_rows(dut, 4, x[1], acc=1)
    await write_rows(dut, 4, x[2] >> 8, shl4=1)
    await ClockCycles(dut.clk_i, 4)
    exp = (x[0] + x[1]) * 16 + (x[2] >> 8)
    for i in range(8):
        assert unpack(await read(dut, 4 + i), 32, cols) == exp[i].tolist()


@cocotb.test()
async def bias_row(dut):
    """The bias comes from a fixed row in either bank."""
    await init(dut)
    cols, r = len(dut.res_data_i) // 24, rng(2)
    bias, x = r.integers(-2**22, 2**22, (2, cols)), r.integers(-2**22, 2**22, (2, 6, cols))
    for i, row in enumerate((60, 200)):
        await write_rows(dut, row, bias[i:i + 1])
        await ClockCycles(dut.clk_i, 4)
        dut.res_bias_i.value, dut.res_bias_addr_i.value = 1, row
        await write_rows(dut, 10, x[i])
        dut.res_bias_i.value = 0
        await ClockCycles(dut.clk_i, 4)
        for k in range(6):
            assert unpack(await read(dut, 10 + k), 32, cols) == (bias[i] + x[i, k]).tolist()


@cocotb.test()
async def beat_access_and_contention(dut):
    """DMA beats and array writes to the same bank must both get through."""
    await init(dut)
    cols, beat = len(dut.res_data_i) // 24, len(dut.ld_data_i)
    r = rng(1)
    rows = max(8, beat // (cols * 32) * 2)
    data = r.integers(-2**31, 2**31, (rows, cols))
    raw = pack(data.flatten(), 32)
    other = r.integers(-2**23, 2**23, (40, cols))
    task = cocotb.start_soon(write_rows(dut, 64, other))
    for i in range(rows * cols * 32 // beat):
        dut.ld_valid_i.value, dut.ld_addr_i.value = 1, i
        dut.ld_data_i.value = raw >> (i * beat) & ((1 << beat) - 1)
        while True:
            await FallingEdge(dut.clk_i)
            if int(dut.ld_ready_o.value):
                break
        await RisingEdge(dut.clk_i)
    dut.ld_valid_i.value = 0
    await task
    await ClockCycles(dut.clk_i, 4)
    for i in range(rows):
        assert unpack(await read(dut, i), 32, cols) == data[i].tolist()
    for i in range(rows * cols * 32 // beat):
        assert int(await read(dut, i, beat=1)) == raw >> (i * beat) & ((1 << beat) - 1)
    for i in range(40):
        assert unpack(await read(dut, 64 + i), 32, cols) == other[i].tolist()
