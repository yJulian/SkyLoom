# SPDX-License-Identifier: Apache-2.0
"""Layout picture for the README:
klayout -z -r scripts/render_gds.py -rd gds=<file> -rd out=<png> [-rd px=1400] [-rd layers=li1,met1,...]"""
import pya

STACK = {  # name: (gds layer, datatype, colour)
    "li1": (67, 20, 0x3B4C6B), "met1": (68, 20, 0x3E7CB1), "met2": (69, 20, 0x2FB5A5),
    "met3": (70, 20, 0xE0A030), "met4": (71, 20, 0xD9546A), "met5": (72, 20, 0x9A7FD1)}
g = globals()
names = g.get("layers", "li1,met1,met2,met3,met4,met5").split(",")
size = int(g.get("px", 1400))

view = pya.LayoutView()
view.set_config("background-color", "#0d1117")
view.set_config("grid-visible", "false")
view.set_config("text-visible", "false")
view.set_config("cell-box-visible", "false")
view.load_layout(g["gds"], True)
view.max_hier()
view.clear_layers()
for name in names:
    layer, datatype, colour = STACK[name]
    p = pya.LayerPropertiesNode()
    p.source = f"{layer}/{datatype}@1"
    p.fill_color = p.frame_color = colour
    p.dither_pattern = 0
    p.width = 0
    p.transparent = True
    view.insert_layer(view.end_layers(), p)
view.zoom_fit()
view.save_image(g["out"], size, size)
