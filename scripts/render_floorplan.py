#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Coloured floorplan of the 8 x 8 chip: which part of the design sits where.

    render_floorplan.py <chip.txt> <tile.txt> <out.png>

Both inputs come from flow/chip/dump_place.tcl. Synthesis flattens the logic, but
registers and memories keep their hierarchical names. Every other cell takes the unit
it is connected to most strongly (label propagation over the netlist), so the borders
between units are an estimate, while the positions are the real ones.
"""
import collections
import re
import sys

from PIL import Image, ImageDraw, ImageFont

UNITS = {  # key: (colour, legend, detail, name pattern)
    "pe": ("#F2A33A", "Processing elements", "4 tiles of 4 x 4 PEs", r"u_core\.u_array\.g_tr.*u_tile"),
    "skew": ("#E8603C", "Array edge", "skew and deskew registers", r"u_core\.(u_array|a_word|res\b)"),
    "wbuf": ("#3F8EE0", "Weight buffer", "16 KiB", r"u_core\.u_wbuf"),
    "abuf": ("#35C2D6", "Activation buffer", "8 KiB", r"u_core\.u_abuf"),
    "acc": ("#36B37E", "Accumulators", "16 KiB and adders", r"u_core\.u_acc"),
    "ppu": ("#B07CF0", "Requantiser", "scale, shift, round, clamp", r"u_core\.u_store\.u_ppu"),
    "dma": ("#EC6FB0", "DMA and AXI", "load, store, bus masters", r"u_core\.(u_load|u_store|lb_|a_beat)|m_axi"),
    "ctrl": ("#C9D34A", "Control", "dispatcher, sequencer, registers", r"u_core\.(u_disp|u_exec|u_csr|instr|retired)|s_axi"),
}
BG, DIE, GREY, TEXT, MUTED = "#0d1117", "#161b22", "#59636e", "#f0f6fc", "#9da7b3"
SCALE, SS = 0.5, 2          # output pixels per um, supersampling


def read(path):
    lines = open(path).read().replace("\\", "").splitlines()
    size = tuple(map(float, lines[0].split()[1:]))
    cells = []
    for line in lines[1:]:
        name, master, x0, y0, x1, y1, *nets = line.split()
        cells.append((name, master, tuple(map(float, (x0, y0, x1, y1))), nets))
    return size, cells


def label(cells, classify, rounds=40):
    """Seeds from names, then majority vote of the neighbours until nothing is left."""
    labels, pins = {}, collections.defaultdict(list)
    for k, (name, _, _, nets) in enumerate(cells):
        out = next((n[1:] for n in nets if n[0] == ">"), "")
        for text in (name, out):
            if (unit := classify(text)) is not None:
                labels[k] = unit
                break
        for n in nets:
            pins[n.lstrip(">")].append(k)
    seeds = len(labels)
    links = collections.defaultdict(list)
    for name, members in pins.items():
        if len(members) <= 24 and not re.match(r"clk|rst|delaynet", name):
            for a in members:
                links[a] += [(b, 1 / len(members)) for b in members if b != a]
    for _ in range(rounds):
        new = {}
        for k in range(len(cells)):
            if k not in labels:
                votes = collections.Counter()
                for b, weight in links[k]:
                    if b in labels:
                        votes[labels[b]] += weight
                if votes:
                    new[k] = votes.most_common(1)[0][0]
        if not new:
            break
        labels.update(new)
    print(f"{len(cells)} cells: {seeds} by name, {len(labels) - seeds} by connection, "
          f"{len(cells) - len(labels)} open")
    return labels


def mix(a, b, t):
    a, b = (tuple(int(c[i:i + 2], 16) for i in (1, 3, 5)) for c in (a, b))
    return tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def font(size, bold=False):
    for name in (f"DejaVuSans{'-Bold' * bold}.ttf",
                 f"/usr/share/fonts/truetype/dejavu/DejaVuSans{'-Bold' * bold}.ttf"):
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            pass
    return ImageFont.load_default(size)


def main(chip_txt, tile_txt, out):
    (die, _), chip = read(chip_txt)
    _, tile = read(tile_txt)
    s = SCALE * SS
    pad, side = 30 * SS, 400 * SS
    span = round(die * s)
    img = Image.new("RGB", (span + 3 * pad + side, span + 2 * pad), BG)
    d = ImageDraw.Draw(img)

    def rect(x0, y0, x1, y1, **kw):      # chip coordinates, origin bottom left
        d.rectangle((pad + x0 * s, pad + span - y1 * s, pad + x1 * s, pad + span - y0 * s), **kw)

    rect(0, 0, die, die, fill=DIE, outline=GREY, width=SS)

    def unit(name):
        return next((k for k, u in UNITS.items() if re.match(u[3], name)), None)

    def pe(name):
        m = re.match(r"g_row\[(\d)\]\.g_col\[(\d)\]", name)
        return m and (int(m[1]), int(m[2]))

    labels = label(chip, unit)
    macros = []
    for k, (name, master, box, _) in enumerate(chip):
        if box[2] - box[0] > 200:
            macros.append((name, master, box, labels[k]))
        else:
            rect(*box, fill=UNITS[labels[k]][0] if k in labels else GREY)

    in_tile = label(tile, pe)
    # four tones, so that direct neighbours differ
    tone = {(0, 0): 0.0, (0, 1): 0.30, (1, 0): 0.52, (1, 1): 0.16}
    amber = UNITS["pe"][0]
    for name, master, (x0, y0, x1, y1), u in macros:
        colour = UNITS[u][0]
        if master == "pe_tile":
            rect(x0, y0, x1, y1, fill=mix(DIE, amber, 0.12))
            for k, (_, _, b, _) in enumerate(tile):
                if k in in_tile:
                    r, c = in_tile[k]
                    rect(x0 + b[0], y0 + b[1], x0 + b[2], y0 + b[3],
                         fill=mix(amber, "#7a2e12", tone[r % 2, c % 2]))
            rect(x0, y0, x1, y1, outline=amber, width=2 * SS)
        else:
            rect(x0, y0, x1, y1, fill=mix(DIE, colour, 0.45), outline=colour, width=2 * SS)
            size = "2 KiB" if "2kbyte" in master else "1 KiB"
            cx, cy = pad + (x0 + x1) / 2 * s, pad + span - (y0 + y1) / 2 * s
            d.text((cx, cy - 11 * SS), UNITS[u][1], fill=TEXT, font=font(17 * SS, True), anchor="mm")
            d.text((cx, cy + 12 * SS), size, fill=TEXT, font=font(16 * SS), anchor="mm")

    x, y = span + 2 * pad, pad
    d.text((x, y), "SkyLoom 8 x 8", fill=TEXT, font=font(30 * SS, True))
    d.text((x, y + 44 * SS), f"{die / 1000:g} x {die / 1000:g} mm, SKY130", fill=MUTED, font=font(18 * SS))
    y += 110 * SS
    for colour, title, detail, _ in UNITS.values():
        d.rounded_rectangle((x, y + 3 * SS, x + 34 * SS, y + 37 * SS), 6 * SS, fill=colour)
        d.text((x + 50 * SS, y - 2 * SS), title, fill=TEXT, font=font(20 * SS, True))
        d.text((x + 50 * SS, y + 24 * SS), detail, fill=MUTED, font=font(16 * SS))
        y += 66 * SS
    y += 14 * SS
    for line in ("Framed blocks are hard macros:", "SRAMs and PE tiles. Shades inside", "a tile separate its 16 PEs.",
                 "Every dot is a standard cell."):
        d.text((x, y), line, fill=MUTED, font=font(16 * SS))
        y += 24 * SS
    img.resize((img.width // SS, img.height // SS), Image.LANCZOS).quantize(
        256, method=Image.Quantize.MAXCOVERAGE, dither=Image.Dither.NONE).save(out, optimize=True)


main(*sys.argv[1:4])
