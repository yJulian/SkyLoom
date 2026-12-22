# SPDX-License-Identifier: Apache-2.0
"""Host platforms for the driver: AXI and PCIe behind the same interface."""
import itertools
import logging

import cocotb
from cocotb.triggers import Event, RisingEdge, with_timeout

from tb.common.util import rng, start

TIMEOUT_US = 4000


class AxiPlatform:
    def __init__(self, dut, stalls=False):
        from cocotbext.axi import AxiBus, AxiLiteBus, AxiLiteMaster, AxiRam
        self.dut = dut
        for name in ("cocotb.tb_pengine_axi_top.s_axil", "cocotb.tb_pengine_axi_top.m_axi_host"):
            logging.getLogger(name).setLevel(logging.WARNING)
        self.csr = AxiLiteMaster(AxiLiteBus.from_prefix(dut, "s_axil"), dut.clk, dut.rst_n,
                                 reset_active_level=False)
        self.ram = AxiRam(AxiBus.from_prefix(dut, "m_axi_host"), dut.clk, dut.rst_n,
                          reset_active_level=False, size=2**24)
        if stalls:
            def gen(salt):
                r = rng(salt)
                return (bool(r.random() < 0.3) for _ in itertools.count())
            for i, ch in enumerate((self.ram.read_if.ar_channel, self.ram.read_if.r_channel,
                                    self.ram.write_if.aw_channel, self.ram.write_if.w_channel,
                                    self.ram.write_if.b_channel)):
                ch.set_pause_generator(gen(50 + i))

    async def init(self):
        await start(self.dut, "clk", "rst_n")
        return self

    async def csr_read(self, off):
        return await self.csr.read_dword(off)

    async def csr_write(self, off, value):
        await self.csr.write_dword(off, value)

    async def push(self, word):
        await self.csr.write(0x20, word.to_bytes(16, "little"))

    async def mem_write(self, addr, data):
        self.ram.write(addr, data)

    async def mem_read(self, addr, n):
        return self.ram.read(addr, n)

    async def wait_irq(self):
        if not int(self.dut.irq.value):
            await with_timeout(RisingEdge(self.dut.irq), TIMEOUT_US, "us")


class PciePlatform:
    """Root complex + UltraScale+ hard IP model. DMA addresses are offsets into
    a host memory region allocated from the root complex."""

    def __init__(self, dut, mps=256, mrrs=512):
        from cocotbext.axi.stream import define_stream
        from cocotbext.pcie.core import RootComplex
        from cocotbext.pcie.xilinx.us import UltraScalePlusPcieDevice
        self.dut = dut
        bus = define_stream("UsPcie", signals=["tdata", "tvalid", "tlast", "tkeep", "tuser", "tready"])[0]
        self.rc = RootComplex()
        self.rc.max_payload_size = {128: 0, 256: 1, 512: 2}[mps]
        self.rc.max_read_request_size = {128: 0, 256: 1, 512: 2}[mrrs]
        self.dev = UltraScalePlusPcieDevice(
            pcie_generation=3, pcie_link_width=16, user_clk_frequency=250e6,
            max_payload_size=512, enable_client_tag=True, enable_extended_tag=False,
            pf0_msi_enable=True, pf0_msi_count=1,
            user_clk=dut.clk,
            rq_bus=bus.from_prefix(dut, "m_axis_rq"), rc_bus=bus.from_prefix(dut, "s_axis_rc"),
            cq_bus=bus.from_prefix(dut, "s_axis_cq"), cc_bus=bus.from_prefix(dut, "m_axis_cc"),
            cfg_max_payload=dut.cfg_max_payload, cfg_max_read_req=dut.cfg_max_read_req,
            cfg_interrupt_msi_enable=dut.cfg_interrupt_msi_enable,
            cfg_interrupt_msi_int=dut.cfg_interrupt_msi_int,
            cfg_interrupt_msi_sent=dut.cfg_interrupt_msi_sent,
            cfg_interrupt_msi_fail=dut.cfg_interrupt_msi_fail,
        )
        logging.getLogger("cocotb.pcie").setLevel(logging.WARNING)
        for x in (self.rc, self.dev, self.dev.rq_sink, self.dev.rc_source, self.dev.cq_source,
                  self.dev.cc_sink):
            x.log.setLevel(logging.WARNING)
        self.rc.make_port().connect(self.dev)
        self.dev.functions[0].configure_bar(0, 4096)
        self.irq = Event()

    async def init(self):
        self.dut.rst_n.value = 0
        for _ in range(10):
            await RisingEdge(self.dut.clk)
        self.dut.rst_n.value = 1
        await self.rc.enumerate()
        fn = self.rc.find_device(self.dev.functions[0].pcie_id)
        await fn.enable_device()
        await fn.set_master()
        await fn.alloc_irq_vectors(1, 1)
        fn.request_irq(0, self._on_irq)
        self.fn, self.bar = fn, fn.bar_window[0]
        self.host = self.rc.mem_pool.alloc_region(2**23)
        self.dma_base = self.host.get_absolute_address(0)
        for _ in range(20):
            await RisingEdge(self.dut.clk)
        return self

    async def _on_irq(self):
        self.irq.set()

    async def csr_read(self, off):
        return await self.bar.read_dword(off)

    async def csr_write(self, off, value):
        await self.bar.write_dword(off, value)

    async def push(self, word):
        # patch host addresses: the driver works with offsets into `host`
        if word & 7 in (1, 4) and not word >> 10 & 1:
            word += self.dma_base << 64
        await self.bar.write(0x20, word.to_bytes(16, "little"))  # one 4 dword TLP

    async def mem_write(self, addr, data):
        self.host[addr:addr + len(data)] = data

    async def mem_read(self, addr, n):
        return bytes(self.host[addr:addr + n])

    async def wait_irq(self):
        await with_timeout(self.irq.wait(), TIMEOUT_US, "us")
        self.irq.clear()


async def make(dut, **kw):
    cls = PciePlatform if dut._name.endswith("pcie_top") else AxiPlatform
    return await cls(dut, **kw).init()
