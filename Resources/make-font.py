#!/usr/bin/env python3
"""Makes Fonts/SheafMaple.ttf, the font of the translations, from MapleMonoNormalNL-NF-CN-Regular.ttf (7.9):
only the characters a translation needs (GB2312, Latin, Greek, symbols), and Chinese ones 1 em wide instead of 1.2.
It has a name of its own, so that it is not mixed up with an installed Maple Mono.
    Resources/make-font.py ~/Library/Fonts/MapleMonoNormalNL-NF-CN-Regular.ttf"""
import pathlib, struct, sys
from struct import pack, unpack

data = pathlib.Path(sys.argv[1]).read_bytes()
tables = {}
for i in range(unpack(">H", data[4:6])[0]):
    tag, _, start, size = unpack(">4sIII", data[12 + 16 * i:28 + 16 * i])
    tables[tag.decode()] = data[start:start + size]

cmap, chars = tables["cmap"], {}
for i in range(unpack(">H", cmap[2:4])[0]):
    platform, encoding, at = unpack(">HHI", cmap[4 + 8 * i:12 + 8 * i])
    if (platform, encoding) == (3, 10):
        for j in range(unpack(">I", cmap[at + 12:at + 16])[0]):
            first, last, glyph = unpack(">III", cmap[at + 16 + 12 * j:at + 28 + 12 * j])
            chars.update({c: glyph + c - first for c in range(first, last + 1)})

def wanted(c):
    if c < 0x2E80: return not 0x2500 <= c < 0x25A0  # no box drawing
    return c < 0x10000 and not 0xE000 <= c < 0xF900 and (c >= 0xFF00 or bool(chr(c).encode("gb2312", "ignore")))
chars = {c: g for c, g in sorted(chars.items()) if wanted(c)}

count, wide = unpack(">H", tables["maxp"][4:6])[0], unpack(">H", tables["hhea"][34:36])[0]
loca = unpack(f">{count + 1}I", tables["loca"])
def outline(g): return tables["glyf"][loca[g]:loca[g + 1]]
def metrics(g):
    h = tables["hmtx"]
    if g < wide: return unpack(">Hh", h[4 * g:4 * g + 4])
    return unpack(">H", h[4 * wide - 4:4 * wide - 2])[0], unpack(">h", h[4 * wide + 2 * (g - wide):][:2])[0]
def parts(g):
    """Where a composite glyph names its parts."""
    o, at, more = outline(g), 10, True
    if not o or unpack(">h", o[:2])[0] >= 0: return
    while more:
        flags = unpack(">H", o[at:at + 2])[0]
        yield at + 2
        at += 4 + (4 if flags & 1 else 2) + (2 if flags & 8 else 4 if flags & 0x40 else 8 if flags & 0x80 else 0)
        more = flags & 0x20

keep = list(dict.fromkeys([0, *chars.values()]))
for g in keep:  # grows while it runs
    keep += [p for p in (unpack(">H", outline(g)[at:at + 2])[0] for at in parts(g)) if p not in keep]
new = {g: i for i, g in enumerate(keep)}

glyf, places, hmtx = b"", [], b""
for g in keep:
    o = bytearray(outline(g))
    for at in parts(g): o[at:at + 2] = pack(">H", new[unpack(">H", o[at:at + 2])[0]])
    width, left = metrics(g)
    if width == 1200: width, left = 1000, left - 100
    places.append(len(glyf))
    glyf += o + b"\0" * (-len(o) % 4)
    hmtx += pack(">Hh", width, left)
places.append(len(glyf))

runs = []
for c, g in chars.items():
    if runs and runs[-1][1] == c - 1 and new[g] == runs[-1][2] + c - runs[-1][0]: runs[-1][1] = c
    else: runs.append([c, c, new[g]])
old, names = tables["name"], {}
for i in range(unpack(">H", old[2:4])[0]):
    platform, _, _, id, size, at = unpack(">6H", old[6 + 12 * i:18 + 12 * i])
    if platform == 3 and id in (0, 2, 5, 9, 11, 13, 14): names[id] = old[unpack(">H", old[4:6])[0] + at:][:size]
names |= {id: s.encode("utf-16-be") for id, s in {1: "Sheaf Maple", 3: "SheafMaple-Regular;7.900", 4: "Sheaf Maple", 6: "SheafMaple-Regular"}.items()}
name, texts = pack(">HHH", 0, len(names), 6 + 12 * len(names)), b""
for id, s in sorted(names.items()):
    name += pack(">6H", 3, 1, 1033, id, len(s), len(texts))
    texts += s

out = {
    "OS/2": tables["OS/2"],
    "cmap": pack(">HHHHI", 0, 1, 3, 10, 12) + pack(">HHIII", 12, 0, 16 + 12 * len(runs), 0, len(runs)) + b"".join(pack(">III", *r) for r in runs),
    "glyf": glyf,
    "head": tables["head"][:8] + b"\0" * 4 + tables["head"][12:],
    "hhea": tables["hhea"][:34] + pack(">H", len(keep)),
    "hmtx": hmtx,
    "loca": pack(f">{len(places)}I", *places),
    "maxp": tables["maxp"][:4] + pack(">H", len(keep)) + tables["maxp"][6:],
    "name": name + texts,
    "post": pack(">I", 0x30000) + tables["post"][4:32],
}
def total(b): return sum(unpack(f">{(len(b) + 3) // 4}I", b + b"\0" * (-len(b) % 4))) & 0xFFFFFFFF
step = 0
while 2 << step <= len(out): step += 1
head, body = pack(">IHHHH", 0x10000, len(out), 16 << step, step, 16 * len(out) - (16 << step)), b""
for tag, b in out.items():
    head += pack(">4sIII", tag.encode(), total(b), 12 + 16 * len(out) + len(body), len(b))
    body += b + b"\0" * (-len(b) % 4)
font = bytearray(head + body)
at = unpack(">I", head[12 + 16 * list(out).index("head") + 8:][:4])[0] + 8
font[at:at + 4] = pack(">I", 0xB1B0AFBA - total(bytes(font)) & 0xFFFFFFFF)
target = pathlib.Path(__file__).parent / "Fonts/SheafMaple.ttf"
target.write_bytes(font)
print(f"{target}: {len(chars)} characters, {len(font) / 1e6:.1f} MB")
