#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Draws the block diagrams in docs/img."""
import pathlib

OUT = pathlib.Path(__file__).parent.parent / "docs/img"
INK, SUB, LINE, BG = "#1f2937", "#5b6675", "#94a3b8", "#ffffff"
FILL = {"host": "#e8edf4", "ctrl": "#fdf0d5", "mem": "#dcebfa", "dma": "#e3f3e6", "core": "#f6dfe0", "none": "#ffffff"}
EDGE = {"host": "#7c8da5", "ctrl": "#c8963e", "mem": "#3f7cb8", "dma": "#4c9a5f", "core": "#b8505a", "none": "#94a3b8"}


class Svg:
    def __init__(self, w, h):
        self.w, self.h, self.e = w, h, []

    def text(self, x, y, s, size=14, color=INK, weight=400, anchor="middle"):
        self.e.append(f'<text x="{x}" y="{y}" font-size="{size}" fill="{color}" font-weight="{weight}" '
                      f'text-anchor="{anchor}">{s}</text>')

    def box(self, x, y, w, h, kind, title, *sub, r=8, size=15):
        self.e.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{FILL[kind]}" '
                      f'stroke="{EDGE[kind]}" stroke-width="1.5"/>')
        n = len(sub)
        y0 = y + h / 2 + 5 - n * 9
        self.text(x + w / 2, y0, title, size, weight=600)
        for i, s in enumerate(sub):
            self.text(x + w / 2, y0 + 19 * (i + 1), s, 12.5, SUB)

    def frame(self, x, y, w, h, title):
        self.e.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="12" fill="none" '
                      f'stroke="{LINE}" stroke-width="1.5" stroke-dasharray="6 5"/>')
        self.text(x + 14, y + 22, title, 13, SUB, 600, "start")

    def line(self, *pts, width=2, both=False, dash=False, color=INK):
        d = "M" + " L".join(f"{x} {y}" for x, y in pts)
        self.e.append(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="{width}" '
                      f'marker-end="url(#a)"' + (' marker-start="url(#a)"' if both else "")
                      + (' stroke-dasharray="4 4"' if dash else "") + "/>")

    def save(self, name):
        (OUT / name).write_text(
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.w} {self.h}" '
            f'font-family="Inter, Segoe UI, Helvetica, Arial, sans-serif">\n'
            f'<defs><marker id="a" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="9" markerHeight="9" '
            f'markerUnits="userSpaceOnUse" orient="auto-start-reverse"><path d="M0 0L10 5L0 10z" fill="{INK}"/>'
            f'</marker></defs>\n<rect width="{self.w}" height="{self.h}" rx="14" fill="{BG}"/>\n'
            + "\n".join(self.e) + "\n</svg>\n")


def architecture():
    s = Svg(1120, 640)
    s.box(24, 60, 150, 130, "host", "Host", "AXI4-Lite + AXI4", "or", "PCIe endpoint")
    s.box(24, 330, 150, 90, "host", "HBM", "AXI4, 512 bit", "(simulated)")
    s.frame(206, 24, 890, 592, "pengine_core")

    s.box(236, 60, 170, 70, "ctrl", "CSR", "instructions, irq, perf")
    s.box(446, 60, 300, 70, "ctrl", "Dispatcher", "3 queues, 4 dependency token counters")
    s.box(236, 200, 170, 90, "dma", "Load unit", "4 commands in flight", "1 beat / cycle")
    s.box(236, 460, 170, 90, "dma", "Store unit", "AXI write bursts")
    s.box(806, 60, 200, 70, "ctrl", "Execute unit", "weight preload + stream")

    s.box(446, 330, 130, 90, "mem", "ABUF", "32 KiB", "256 bit")
    s.box(646, 180, 260, 60, "mem", "WBUF", "64 KiB, 256 bit")
    s.box(646, 290, 260, 170, "core", "Systolic array", "32 x 32 PEs, WS / OS", "1 / 2 / 4 / 8 bit activations",
          "1 / 2 / 4 bit weights", size=17)
    s.box(646, 505, 260, 76, "mem", "Accumulator", "32 KiB, 1024 bit, two halves", "32 bit add, shift, bias")
    s.box(446, 505, 130, 76, "core", "PPU", "scale, clamp, pack")

    s.line((174, 95), (232, 95), both=True)
    s.line((406, 95), (442, 95))
    s.line((746, 95), (802, 95))
    s.line((596, 130), (596, 156), (321, 156), (321, 196), dash=True)
    s.line((956, 130), (956, 375), (910, 375), dash=True)
    # data
    s.line((174, 165), (200, 165), (200, 235), (232, 235), width=4)
    s.line((174, 355), (218, 355), (218, 262), (232, 262), width=4)
    s.line((406, 210), (642, 210), width=4)
    s.line((406, 262), (511, 262), (511, 326), width=4)
    s.line((576, 375), (642, 375), width=4)
    s.line((776, 240), (776, 286), width=4)
    s.line((776, 460), (776, 501), width=4)
    s.line((642, 543), (580, 543), width=4)
    s.line((511, 505), (511, 424), width=4)
    s.line((776, 581), (776, 600), (321, 600), (321, 554), width=4)
    s.line((446, 400), (321, 400), (321, 456), width=4)
    s.line((232, 520), (99, 520), (99, 424), width=4)
    s.line((232, 490), (190, 490), (190, 178), (178, 178), width=4)
    s.text(600, 200, "weights", 12, SUB)
    s.text(452, 254, "activations", 12, SUB)
    s.text(530, 470, "next", 12, SUB, anchor="start")
    s.text(530, 486, "layer", 12, SUB, anchor="start")
    s.text(470, 593, "raw results", 12, SUB)
    s.text(1080, 598, "thick = data, dashed = control", 12, SUB, anchor="end")
    s.save("architecture.svg")


def dataflows():
    s = Svg(1120, 470)
    for ox, title, sub in ((20, "Output stationary (OS)", "sums stay in the PE, best for long K"),
                           (570, "Weight stationary (WS)", "weights stay in the PE, best for large batches")):
        s.text(ox + 265, 36, title, 19, weight=600)
        s.text(ox + 265, 58, sub, 13, SUB)
        for r in range(3):
            for c in range(3):
                x, y = ox + 130 + c * 118, 130 + r * 88
                ws = ox > 100
                s.box(x, y, 82, 54, "core", "&#931; a&#183;w" if not ws else "w", size=15)
                if c < 2:
                    s.line((x + 82, y + 27), (x + 114, y + 27), color=EDGE["mem"])
                if r < 2:
                    s.line((x + 41, y + 54), (x + 41, y + 84))
        for r in range(3):
            y = 157 + r * 88
            s.line((ox + 92, y), (ox + 126, y), color=EDGE["mem"])
            s.text(ox + 84, y + 5, "a" + "&#160;&#183;" * r, 15, EDGE["mem"], 600, "end")
        for c in range(3):
            x = ox + 171 + c * 118
            s.line((x, 100), (x, 126), dash=ox > 100)
            s.text(x, 92, "w" if ox < 100 else "w (preload)", 13 if ox > 100 else 15, INK, 600)
            s.line((x, 360), (x, 392))
            s.text(x, 412, "drain" if ox < 100 else "psum", 13, SUB)
    s.text(285, 446, "drain overlaps the next tile: K + ROWS - 1 cycles", 13)
    s.text(835, 446, "shadow registers hide the weight load: M cycles if M &gt; 2 ROWS", 13)
    s.save("dataflows.svg")


def precision():
    s = Svg(1120, 330)
    s.text(560, 34, "One PE, one cycle: two 8 bit containers in, one dot product out", 18, weight=600)
    modes = (("A8W4", 1, "1 MAC", "8 b x 4 b", ("a0",), ("w0",)),
             ("A4W4", 2, "2 MACs", "4 b x 4 b", ("a1", "a0"), ("w1", "w0")),
             ("A2W2", 4, "4 MACs", "2 b x 2 b", ("a3", "a2", "a1", "a0"), ("w3", "w2", "w1", "w0")),
             ("A1W1", 8, "8 MACs", "XNOR + popcount", [str(i) for i in range(7, -1, -1)], [str(i) for i in range(7, -1, -1)]))
    for i, (name, n, macs, desc, a, w) in enumerate(modes):
        x = 40 + i * 268
        s.text(x + 116, 80, name, 17, weight=600)
        for row, (cells, kind) in enumerate(((a, "mem"), (w, "ctrl"))):
            y = 100 + row * 56
            cw = 232 / n
            for j, c in enumerate(cells):
                xx, ww = x + j * cw, cw
                if name == "A8W4" and row == 1:
                    s.box(x, y, 116, 40, "none", "unused", r=4, size=12)
                    xx, ww = x + 116, 116
                s.box(xx, y, ww, 40, kind, c, r=4, size=13)
        s.text(x + 116, 238, macs, 22, weight=600)
        s.text(x + 116, 262, desc, 13, SUB)
    s.text(560, 306, "Peak of the 32 x 32 array: 1024 / 2048 / 4096 / 8192 MACs per cycle. "
                     "8 bit weights run as two A8W4 passes.", 13.5, SUB)
    s.save("precision.svg")


architecture()
dataflows()
precision()
