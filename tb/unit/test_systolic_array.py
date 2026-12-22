# SPDX-License-Identifier: Apache-2.0
"""Drives the bare array and checks the timing contracts in its header."""
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from pengine import Prec, layout
from tb.common.util import pack, random_operands, rng, start, unpack


class Bench:
    def __init__(self, dut):
        self.dut, self.results = dut, []
        self.rows, self.cols = len(dut.a_i) // 8, len(dut.w_i) // 8

    async def init(self, ws, prec, uns):
        d = self.dut
        d.cfg_ws_i.value, d.cfg_prec_i.value, d.cfg_a_unsigned_i.value = ws, prec, uns
        self.idle()
        await start(d)
        cocotb.start_soon(self.monitor())

    def idle(self):
        for s in ("a_valid_i", "a_first_i", "swap_i", "w_load_i", "drain_start_i"):
            getattr(self.dut, s).value = 0

    async def monitor(self):
        while True:
            await FallingEdge(self.dut.clk_i)
            if int(self.dut.res_valid_o.value):
                self.results.append(unpack(self.dut.res_o.value, 24, self.cols))

    async def play(self, schedule):
        """schedule: {cycle: {signal: value}}"""
        for t in range(max(schedule) + 1):
            self.idle()
            for sig, val in schedule.get(t, {}).items():
                getattr(self.dut, sig).value = val
            await RisingEdge(self.dut.clk_i)
        self.idle()
        await ClockCycles(self.dut.clk_i, 2 * (self.rows + self.cols) + 8)


@cocotb.test()
@cocotb.parametrize(prec=list(Prec), uns=[False, True])
async def os_back_to_back(dut, prec, uns):
    """Three OS tiles of different depth at the minimum legal distance."""
    b, r = Bench(dut), rng(prec)
    await b.init(0, prec, uns)
    sched, exp, t = {}, [], 0
    for kc in (1, 7, 20):
        a, w = random_operands(r, prec, b.rows, kc * prec.per_pe, b.cols, uns)
        aw = layout.pack_act_os(a, prec, b.rows)[0]
        ww = layout.pack_weights(w, prec, b.cols, 1)[0]
        for k in range(kc):
            sched.setdefault(t + k, {}).update(a_i=pack(aw[k], 8), w_i=pack(ww[k], 8), a_valid_i=1,
                                               a_first_i=int(k == 0))
        t += kc - 1 + b.rows  # earliest drain = first cycle of the next tile
        sched.setdefault(t, {})["drain_start_i"] = 1
        exp.append((a @ w)[::-1])  # bottom row first
    await b.play(sched)
    np.testing.assert_array_equal(np.array(b.results), np.concatenate(exp))


@cocotb.test()
@cocotb.parametrize(prec=list(Prec), uns=[False, True])
async def ws_shadow_load(dut, prec, uns):
    """The next weights are loaded while the array computes with the old ones."""
    b, r = Bench(dut), rng(10 + prec)
    await b.init(1, prec, uns)
    m = 2 * b.rows + 3
    sched, exp, t = {}, [], 0
    for _ in range(3):
        a, w = random_operands(r, prec, m, b.rows * prec.per_pe, b.cols, uns)
        aw = layout.pack_act_ws(a, prec, b.rows)[0]
        ww = layout.pack_weights(w, prec, b.cols, b.rows)[0]
        for i in range(b.rows):
            sched.setdefault(t + i, {}).update(w_load_i=1, w_i=pack(ww[b.rows - 1 - i], 8))
        swap = t + b.rows
        if exp:
            swap = max(t + b.rows, prev_swap + m)  # coincides with the last old operand
        sched.setdefault(swap, {})["swap_i"] = 1
        for i in range(m):
            sched.setdefault(swap + 1 + i, {}).update(a_valid_i=1, a_i=pack(aw[i], 8))
        prev_swap = swap
        t = swap + b.rows - 1
        exp.append(a @ w)
    await b.play(sched)
    np.testing.assert_array_equal(np.array(b.results), np.concatenate(exp))
