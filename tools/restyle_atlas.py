# -*- coding: utf-8 -*-
"""只把地图背景改成参考图样式（深色圆角网格），电线/图标等其余 region 保持原图。
只重画图集中的固定 region，不改任何渲染代码：
  地图 (0,0,256,256) -> 8x8 深色圆角子网格（1 格 1 tile，平铺烘焙后与电路格 1:1 对齐）
LOD 图集由编辑后的全分辨率 region 等比缩小贴回，布局不变。
运行: python tools/restyle_atlas.py   （原图备份在 tools/atlas_backup/，始终从备份出发可重复运行）
"""
import os
import shutil
import numpy as np
from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ATLAS = os.path.join(ROOT, "atlas")
BACKUP = os.path.join(ROOT, "tools", "atlas_backup")
S = 4  # 超采样倍率（圆角抗锯齿）

# 参考图实测色
BG = (13, 16, 27, 255)          # 网格缝隙/背景 #0D101B
TILE_TOP = (24, 28, 38)         # tile 竖直渐变顶
TILE_BOT = (27, 30, 42)         # tile 竖直渐变底


def _down(img):
    return img.resize((img.width // S, img.height // S), Image.LANCZOS)


def _grad(w, h, top, bot):
    t = np.linspace(0.0, 1.0, h)[:, None, None]
    a = np.array(top, float)[None, None, :] * (1 - t) + np.array(bot, float)[None, None, :] * t
    return np.repeat(a.astype(np.uint8), w, axis=1)


def _paste_grad(dst, x, y, w, h, radius, top, bot):
    """dst 与 x/y 均已超采样 S 倍；w/h/radius 为最终像素尺寸"""
    W, H = w * S, h * S
    tile = Image.fromarray(_grad(W, H, top, bot), "RGB").convert("RGBA")
    m = Image.new("L", (W, H), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, W - 1, H - 1], radius=radius * S, fill=255)
    tile.putalpha(m)
    dst.paste(tile, (x, y), tile)


def paint_map(img):
    """256x256 -> 8x8 子网格: pitch 32, tile 28 (87.5%), gap 4, 圆角 6"""
    x0, y0, side = 0, 0, 256
    big = Image.new("RGBA", (side * S, side * S), BG)
    for gy in range(8):
        for gx in range(8):
            _paste_grad(big, (gx * 32 + 2) * S, (gy * 32 + 2) * S, 28, 28, 6,
                        TILE_TOP, TILE_BOT)
    img.paste(_down(big), (x0, y0))


REGIONS = [(0, 0, 256, 256)]


def restyle_map(img):
    paint_map(img)


def main():
    os.makedirs(BACKUP, exist_ok=True)
    skins = ["图集.png", "图集2.png", "图集3.png", "图集4.png"]
    edited = {}
    for name in skins:
        p = os.path.join(ATLAS, name)
        bak = os.path.join(BACKUP, name)
        if not os.path.exists(bak):
            shutil.copy2(p, bak)
        # 始终从备份（原图）出发，保证脚本可重复运行
        img = Image.open(bak).convert("RGBA")
        restyle_map(img)
        img.save(p)
        edited[name] = img
        print("restyled", name, img.size)
    # LOD: 从编辑后的图集4 等比缩小贴回（布局不变；缩放比按实际文件宽度算）
    src = edited["图集4.png"]
    for name in ["图集4LOD1.png", "图集8LOD2.png"]:
        p = os.path.join(ATLAS, name)
        bak = os.path.join(BACKUP, name)
        if not os.path.exists(bak):
            shutil.copy2(p, bak)
        img = Image.open(bak).convert("RGBA")
        scale = img.width / float(src.width)
        for (x, y, w, h) in REGIONS:
            reg = src.crop((x, y, x + w, y + h))
            tw, th = max(1, int(w * scale)), max(1, int(h * scale))
            reg = reg.resize((tw, th), Image.LANCZOS)
            img.paste(reg, (int(x * scale), int(y * scale)))
        img.save(p)
        print("restyled", name, img.size)
    print("done; backups in", BACKUP)


if __name__ == "__main__":
    main()
