# SPDX-License-Identifier: Apache-2.0
import cocotb
from cocotb.utils import get_sim_time
from cocotbext.axi import AxiBus, AxiMaster

from tb.common.util import rng, start


@cocotb.test()
async def data_and_timing(dut):
    dut.rst_n.value = 0
    axi = AxiMaster(AxiBus.from_prefix(dut, "s_axi"), dut.clk, dut.rst_n, reset_active_level=False)
    await start(dut, "clk", "rst_n")
    r = rng()
    data = r.bytes(64 * 256)
    await axi.write(0x4000, data)
    assert (await axi.read(0x4000, len(data))).data == data
    await axi.write(0x4000 + 70, b"partial")
    assert (await axi.read(0x4000 + 64, 32)).data == data[64:70] + b"partial" + data[77:96]

    async def read_time(addr, n):
        t = get_sim_time("ns")
        await axi.read(addr, n)
        return (get_sim_time("ns") - t) / 2
    await read_time(0x8000, 64)
    hit, miss = await read_time(0x8000, 64), await read_time(0x8000 + (1 << 24), 64)
    assert miss >= hit + 20, (hit, miss)
    long = await read_time(0x4000, 64 * 256)
    assert long < 256 * 1.5, f"streaming should approach one beat per cycle, took {long}"
