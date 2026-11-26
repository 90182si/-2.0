# -*- coding: utf-8 -*-
"""观感预览：只改地图背景（深色圆角网格），电线保持原样（细色线，无节点）。
用编辑后图集4 的真实地图 region + 原 palette 线色合成，pitch 40 与参考图同尺度。
主路径=电线A 高电平；横支=电线A 低电平；右竖段=电线B 高/低。"""
import os
import numpy as np
from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
atlas = Image.open(os.path.join(ROOT, "atlas", "图集4.png")).convert("RGBA")
tile_src = atlas.crop((2, 2, 30, 30))          # 地图子网格 tile 28px

PITCH, TILE = 40, 35
W, H = 20 * PITCH, 16 * PITCH
BG = (13, 16, 27, 255)
img = Image.new("RGBA", (W, H), BG)
tile = tile_src.resize((TILE, TILE), Image.LANCZOS)
for gy in range(H // PITCH):
    for gx in range(W // PITCH):
        img.paste(tile, (gx * PITCH + 2, gy * PITCH + 2), tile)

# 原 GetWireColor palette × 255（电线 stub 为白，shader 乘 palette 后即线色）
A_HI = (185, 42, 60, 255)
A_LO = (74, 9, 18, 255)
B_HI = (34, 174, 103, 255)
B_LO = (8, 65, 35, 255)

main = [(9, 0), (9, 1), (10, 2), (10, 3), (10, 4), (11, 5), (11, 6), (11, 7),
        (11, 8), (11, 9), (10, 10), (10, 11), (10, 12), (9, 13), (9, 14), (8, 15)]
low_branch = [(11, 8), (12, 8), (13, 8), (14, 8), (15, 8)]
cool_seg = [(17, 3), (17, 4), (17, 5), (17, 6), (16, 7), (16, 8), (16, 9)]

d = ImageDraw.Draw(img)


def center(c):
    return (c[0] * PITCH + PITCH / 2, c[1] * PITCH + PITCH / 2)


def link(path, col):
    # 原端子 stub 宽 6 atlas px = 6 世界 px → pitch40 下约 2px
    for a, b in zip(path, path[1:]):
        d.line([center(a), center(b)], fill=col, width=2)


link(main, A_HI)
link(low_branch, A_LO)
link(cool_seg[:5], B_HI)
link(cool_seg[4:], B_LO)

out = os.path.join(ROOT, "tools", "preview_map_style.png")
img.convert("RGB").save(out)
print("saved", out)
