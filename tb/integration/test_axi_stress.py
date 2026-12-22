# SPDX-License-Identifier: Apache-2.0
"""AXI specific: random back pressure, queue overflow, illegal opcodes."""
import cocotb
import numpy as np
from cocotb.triggers import ClockCycles

from pengine import Driver, Prec
from tb.common.platform import AxiPlatform
from tb.common.util import random_operands, rng


@cocotb.test()
async def random_backpressure(dut):
    drv = await Driver.probe(await AxiPlatform(dut, stalls=True).init())
    r, g = rng(1), drv.g
    for i in range(4):
        a, w = random_operands(r, Prec.A4W4, g.rows * 2 + i, g.rows * 2 + 5, g.cols + 9)
        got = await drv.matmul(a, w, Prec.A4W4, ws=bool(i % 2))
        np.testing.assert_array_equal(got, a @ w)


@cocotb.test()
async def sticky_errors(dut):
    p = await AxiPlatform(dut).init()
    # an EXEC NOP that waits for a token which never comes blocks the queue
    for _ in range(40):
        await p.push(0 | 1 << 3 | 1 << 8)
    assert await p.csr_read(0x14) & 0b11 == 0b11
    assert await p.csr_read(0x30) == 0
    p = await AxiPlatform(dut).init()
    await p.push(7)
    await ClockCycles(dut.clk, 10)
    assert await p.csr_read(0x14) == 0b1000
    await p.csr_write(0x14, 0b1000)
    assert await p.csr_read(0x14) == 0
