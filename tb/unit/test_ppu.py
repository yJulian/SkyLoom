# SPDX-License-Identifier: Apache-2.0
import cocotb
import numpy as np
from cocotb.triggers import FallingEdge, RisingEdge

from pengine import Prec, Program, layout
from tb.common.util import pack, rng, start, unpack


@cocotb.test()
@cocotb.parametrize(prec=list(Prec), unsigned=[False, True])
async def requantise(dut, prec, unsigned):
    """Compares with the bit exact numpy model under random grant stalls."""
    r = rng(prec)
    cols, word = len(dut.acc_row_i) // 32, len(dut.abuf_data_o) // 8
    if cols * prec.a_bits < 8:
        return  # sub-byte rows are not supported
    slots = word * 8 // (cols * prec.a_bits)
    nrows, mult, shift = 9, int(r.integers(1, 65536)), int(r.integers(8, 40))
    span = max(4, (1 << (shift + 9)) // mult)
    acc = r.integers(-min(span, 2**31), min(span, 2**31), (32, cols))
    acc[3, 0], acc[4, 0] = -2**31, 2**31 - 1
    dut.start_i.value = dut.acc_gnt_i.value = dut.acc_valid_i.value = 0
    await start(dut)

    pipe = [None, None]

    async def memory():
        while True:
            await FallingEdge(dut.clk_i)
            gnt = int(dut.acc_req_o.value) and r.random() < 0.6
            dut.acc_gnt_i.value = int(gnt)
            pipe.append(int(dut.acc_addr_o.value) if gnt else None)
            await RisingEdge(dut.clk_i)
            addr = pipe.pop(0)
            dut.acc_valid_i.value = int(addr is not None)
            if addr is not None:
                dut.acc_row_i.value = pack(acc[addr], 32)

    cocotb.start_soon(memory())
    for slot in range(slots):
        p = Program()
        p.requant(prec, 2, 100, nrows, mult, shift, slot=slot, unsigned=unsigned)
        dut.cmd_i.value = p.words()[0]
        dut.start_i.value = 1
        await RisingEdge(dut.clk_i)
        dut.start_i.value = 0
        exp = layout.requant(acc[2:2 + nrows], mult, shift, prec.a_bits, unsigned)
        nbytes = cols * prec.a_bits // 8
        for i in range(nrows):
            while True:
                await FallingEdge(dut.clk_i)
                if int(dut.abuf_we_o.value):
                    break
            assert int(dut.abuf_addr_o.value) == 100 + i
            assert int(dut.abuf_be_o.value) == ((1 << nbytes) - 1) << (slot * nbytes)
            bits = (exp[i] > 0) if prec == Prec.A1W1 else exp[i]
            got = int(dut.abuf_data_o.value) >> (slot * nbytes * 8)
            assert unpack(got, prec.a_bits, cols, False) == unpack(pack(bits, prec.a_bits),
                                                                  prec.a_bits, cols, False)
        while not int(dut.done_o.value):
            await FallingEdge(dut.clk_i)
        await RisingEdge(dut.clk_i)
