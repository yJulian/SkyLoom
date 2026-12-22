# SPDX-License-Identifier: Apache-2.0
"""Runs random token programs against units with random latency and checks that
every dependency expressed by the program builder is respected."""
import random

import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

from pengine import Program, Unit
from tb.common.util import SEED, start


@cocotb.test()
@cocotb.parametrize(seed=range(5))
async def ordering(dut, seed):
    rnd = random.Random(SEED * 100 + seed)
    prog, deps, last = Program(), [], {}
    pending = {u: [] for u in Unit}

    def issue(unit):
        prog.nop(unit)
        idx = len(prog.instrs) - 1
        deps.extend((src, idx) for src in pending[unit])
        pending[unit] = []
        last[unit] = idx

    for _ in range(60):
        issue(rnd.choice(list(Unit)))
        src, dst = rnd.choice([(0, 1), (1, 0), (1, 2), (2, 1)])
        if rnd.random() < 0.5 and Unit(src) in last and not prog._pending[Unit(dst)]:
            n = len(prog.instrs)
            prog.sync(Unit(src), Unit(dst))
            if len(prog.instrs) == n:  # no helper instruction inserted
                pending[Unit(dst)].append(last[Unit(src)])
    prog.finish()
    unit_of = [i.unit for i in prog.instrs]

    dut.push_i.value = dut.u_ready_i.value = dut.done_i.value = 0
    dut.done_hdr_i.value = 0
    await start(dut)
    started, finished, irqs, now = {}, {}, [], [0]
    per_unit = {u: [i for i, x in enumerate(unit_of) if x == u] for u in Unit}

    async def units():
        busy, pos = {}, {u: 0 for u in Unit}
        while True:
            await FallingEdge(dut.clk_i)
            now[0] += 1
            done, hdr, ready = 0, 0, 0
            valid = int(dut.u_valid_o.value)
            irqs.append(int(dut.irq_o.value))
            for u in Unit:
                if u in busy:
                    busy[u] -= 1
                    if busy[u] == 0:
                        idx = per_unit[u][pos[u]]
                        finished[idx] = now[0]
                        done |= 1 << u
                        hdr |= (prog.instrs[idx].word & 0xFF) << (8 * u)
                        pos[u] += 1
                        del busy[u]
                elif valid >> u & 1:
                    idx = per_unit[u][pos[u]]
                    word = int(dut.u_instr_o.value) >> (128 * u) & ((1 << 128) - 1)
                    assert word == prog.instrs[idx].word
                    ready |= 1 << u
                    started[idx] = now[0]
                    busy[u] = rnd.randint(1, 12)
            dut.done_i.value, dut.done_hdr_i.value, dut.u_ready_i.value = done, hdr, ready

    cocotb.start_soon(units())
    for w in prog.words():
        while True:
            await FallingEdge(dut.clk_i)
            if int(dut.free_o.value) > 0:
                break
        dut.push_i.value, dut.instr_i.value = 1, w
        await RisingEdge(dut.clk_i)
        dut.push_i.value = 0
    for _ in range(5000):
        await RisingEdge(dut.clk_i)
        if len(finished) == len(prog.instrs):
            break
    await ClockCycles(dut.clk_i, 4)
    assert len(finished) == len(prog.instrs), "deadlock"
    assert deps
    for a, b in deps:
        assert started[b] > finished[a], f"instruction {b} overtook {a}"
    assert sum(irqs) == 1
    assert int(dut.busy_o.value) == 0
    assert int(dut.retired_o.value) == len(prog.instrs)
