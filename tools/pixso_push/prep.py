# 从当前 Godot 图集4.png 裁出要推送到 Pixso 的三个 region，并把 Pixso 截图 base64 解码成 png 供目视
from PIL import Image
import os, re, base64

D = os.path.dirname(os.path.abspath(__file__))
im = Image.open(r'F:\godot\无限地图\atlas\图集4.png').convert('RGBA')
regs = {'map': (0, 0, 256, 256), 'led': (896, 128, 128, 128), 'mcu': (768, 256, 128, 128)}
for k, (x, y, w, h) in regs.items():
    p = os.path.join(D, k + '.png')
    im.crop((x, y, x + w, y + h)).save(p, optimize=True)
    print(k, os.path.getsize(p), 'b64len', len(base64.b64encode(open(p, 'rb').read())))

spill = r'C:\Users\ADMINI~1\AppData\Local\Temp\dsh-spill-37Bgbk\session-03fe87e2e851\7b641db5e92d-mcp__pixso__take_screenshot.txt'
t = open(spill, encoding='utf-8').read()
m = re.search(r'"base64":\s*"([A-Za-z0-9+/=]+)"', t)
out = os.path.join(D, 'pixso_before.png')
open(out, 'wb').write(base64.b64decode(m.group(1)))
print('screenshot decoded', os.path.getsize(out))
