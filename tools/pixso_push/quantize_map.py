import base64, hashlib, os
from PIL import Image

d = os.path.dirname(os.path.abspath(__file__))
src = Image.open(os.path.join(d, 'map.png')).convert('RGB')
best = None
for colors in (32, 48, 64, 96):
    q = src.quantize(colors=colors, method=Image.MEDIANCUT)
    rgb = q.convert('RGB')
    diff = max(abs(a - b) for pa, pb in zip(src.getdata(), rgb.getdata()) for a, b in zip(pa, pb))
    p = os.path.join(d, 'map_q.png')
    q.save(p, optimize=True)
    size = os.path.getsize(p)
    print(colors, 'maxdiff', diff, 'bytes', size)
    if diff <= 6 and (best is None or size < best[0]):
        best = (size, colors, p)
size, colors, p = best
raw = open(p, 'rb').read()
print('CHOSEN', colors, 'bytes', size, 'sha1', hashlib.sha1(raw).hexdigest())
b64 = base64.b64encode(raw).decode()
print('B64LEN', len(b64))
for i in range(0, len(b64), 100):
    print(b64[i:i + 100])