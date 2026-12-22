# SPDX-License-Identifier: Apache-2.0
import cocotb
from cocotb.triggers import Timer

from pengine import Prec
from tb.common.util import rng, sx


def model(prec, uns, a, w):
    p = Prec(prec)
    total = 0
    for i in range(p.per_pe):
        ai = a >> (i * p.a_bits) & ((1 << p.a_bits) - 1)
        wi = w >> (i * (8 // p.per_pe)) & ((1 << p.w_bits) - 1)
        if p == Prec.A1W1:
            total += 1 if ai == wi else -1
        else:
            total += (ai if uns else sx(ai, p.a_bits)) * sx(wi, p.w_bits)
    return total


@cocotb.test()
async def exhaustive_weights(dut):
    """All weights against corner and random activations in every mode."""
    r = rng()
    acts = {0, 0xFF, 0x80, 0x7F, 0x88, 0x77, 0xAA, 0x55, *map(int, r.integers(0, 256, 40))}
    for prec in range(4):
        for uns in (0, 1):
            dut.prec_i.value = prec
            dut.a_unsigned_i.value = uns
            for a in sorted(acts):
                dut.a_i.value = a
                for w in range(256):
                    dut.w_i.value = w
                    await Timer(1, "ns")
                    got, exp = dut.p_o.value.to_signed(), model(prec, uns, a, w)
                    assert got == exp, f"{Prec(prec).name} uns={uns} a={a:#x} w={w:#x}: {got} != {exp}"
