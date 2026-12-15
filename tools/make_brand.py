"""Draws BitBrain's logo and README banner in Aseprite's look.

Usage: python tools/make_brand.py [path to Aseprite's data/fonts/aseprite_font.png]

The logo is a 16 x 16 drawing in three colours of DawnBringer 32, the palette
Aseprite starts with. Text is set in the Aseprite Font (c) David Capello,
CC BY 4.0, read from your own Aseprite installation: the font file itself is
not part of this repository.
"""
import os
import re
import sys
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(os.path.dirname(HERE), "docs", "brand")

# DawnBringer 32
INK, PINK, PLUM = (34, 32, 52, 255), (215, 123, 186, 255), (118, 66, 138, 255)
# Aseprite's default theme
FACE, BAR, DESK, BUTTON = (211, 203, 190, 255), (125, 146, 158, 255), (101, 85, 97, 255), (198, 198, 198, 255)
SHADE, WHITE, BLACK = (149, 129, 116, 255), (255, 255, 255, 255), (0, 0, 0, 255)
YELLOW, GREEN = (251, 242, 54, 255), (106, 190, 48, 255)
DB32 = ["000000", "222034", "45283c", "663931", "8f563b", "df7126", "d9a066", "eec39a", "fbf236", "99e550", "6abe30",
        "37946e", "4b692f", "524b24", "323c39", "3f3f74", "306082", "5b6ee1", "639bff", "5fcde4", "cbdbfc", "ffffff",
        "9badb7", "847e87", "696a6a", "595652", "76428a", "ac3232", "d95763", "d77bba", "8f974a", "8a6f30"]

BRAIN = """
................
...OOO.OOOO.OO..
..OPPPOPPPPOPPO.
.OPPPPPPPPPPPPPO
.OPDDDPPDDDPPDPO
OPPPPPDPPPPDPDPO
OPDDPPDPDDPPPPPO
OPPPDPPPPPDPDDPO
.OPPPPDDPPPPPPPO
.OPPDPPPPDDPPPO.
..OOPPPPPPPPOO..
....OOOOOPPPO...
.........OPPO...
.........OPPO...
..........OO....
................
"""


# The three rules, as 16 x 16 icons: an option waiting to be picked, a lock, a tick.
RULES = ["""
................
.OO.OO.OO.OO.OO.
.O............O.
................
.O...PPPPPP...O.
.O...PDPPPP...O.
.....PPPPDP.....
.O...PPDPPP...O.
.O...PPPPPP...O.
.....PPPPPP.....
.O............O.
.O............O.
................
.O............O.
.OO.OO.OO.OO.OO.
................
""", """
................
.....OOOOOO.....
....OO....OO....
....O......O....
....O......O....
..OOOOOOOOOOOO..
..OYYYYYYYYYYO..
..OYYYYYYYYYYO..
..OYYYYOOYYYYO..
..OYYYYOOYYYYO..
..OYYYYOOYYYYO..
..OYYYYYYYYYYO..
..OYYYYYYYYYYO..
..OOOOOOOOOOOO..
................
................
""", """
................
................
.............OO.
............OGGO
...........OGGO.
..........OGGO..
.OO......OGGO...
OGGO....OGGO....
OGGGO..OGGO.....
.OGGGOOGGO......
..OGGGGGO.......
...OGGGO........
....OGO.........
.....O..........
................
................
"""]


def grid(text):
    rows = text.strip().split("\n")
    assert len(rows) == 16 and all(len(r) == 16 for r in rows), [len(r) for r in rows]
    colours = {".": (0, 0, 0, 0), "O": INK, "P": PINK, "D": PLUM, "Y": YELLOW, "G": GREEN}
    im = Image.new("RGBA", (16, 16))
    for y, row in enumerate(rows):
        for x, c in enumerate(row):
            im.putpixel((x, y), colours[c])
    return im


def brain():
    return grid(BRAIN)


def load_font(path):
    im = Image.open(path).convert("RGBA")
    px, (w, h) = im.load(), im.size
    border = px[0, 0]
    def blank_row(y): return all(px[x, y] == border for x in range(w))
    glyphs, code, y = {}, 32, 0
    while y < h:
        if blank_row(y):
            y += 1
            continue
        y0 = y
        while y < h and not blank_row(y):
            y += 1
        def blank_col(x): return all(px[x, yy] == border for yy in range(y0, y))
        x = 0
        while x < w:
            if blank_col(x):
                x += 1
                continue
            x0 = x
            while x < w and not blank_col(x):
                x += 1
            glyphs[chr(code)] = [[px[xx, yy][3] > 0 and px[xx, yy] != border for xx in range(x0, x)]
                                 for yy in range(y0, y)]
            code += 1
    return glyphs


def text_width(font, text, scale=1):
    return sum(len(font.get(c, font["?"])[0]) for c in text) * scale


def text(im, font, x, y, words, colour, scale=1, tight=False):
    for c in words:
        glyph = font.get(c, font["?"])
        if tight and c != " ":
            ink = max((gx for row in glyph for gx, on in enumerate(row) if on), default=0)
            glyph = [row[:ink + 2] for row in glyph]
        for gy, row in enumerate(glyph):
            for gx, on in enumerate(row):
                if on:
                    im.paste(colour, (x + gx * scale, y + gy * scale, x + (gx + 1) * scale, y + (gy + 1) * scale))
        x += len(glyph[0]) * scale
    return x


def box(im, x0, y0, x1, y1, colour):
    im.paste(colour, (x0, y0, x1, y1))


def window(im, font, x0, y0, x1, y1, title):
    """An Aseprite dialog: black outline, bar with a title and a close box."""
    box(im, x0, y0, x1, y1, BLACK)
    box(im, x0 + 1, y0 + 1, x1 - 1, y1 - 1, FACE)
    box(im, x0 + 1, y0 + 1, x1 - 1, y0 + 13, BAR)
    text(im, font, x0 + 4, y0 + 4, title, WHITE)
    cx, cy = x1 - 11, y0 + 3
    box(im, cx, cy, cx + 8, cy + 8, BLACK)
    box(im, cx + 1, cy + 1, cx + 7, cy + 7, FACE)
    for i in range(2, 6):
        im.putpixel((cx + i, cy + i), BLACK)
        im.putpixel((cx + 7 - i, cy + i), BLACK)
    box(im, x0 + 1, y1 - 2, x1 - 1, y1 - 1, SHADE)


def button(im, font, x0, y0, w, label, pressed=False):
    """An Aseprite button, 13 high, label centred."""
    x1, y1 = x0 + w, y0 + 13
    box(im, x0 + 1, y0, x1 - 1, y1, BLACK)
    box(im, x0, y0 + 1, x1, y1 - 1, BLACK)
    box(im, x0 + 1, y0 + 1, x1 - 1, y1 - 1, WHITE if not pressed else SHADE)
    box(im, x0 + 1, y0 + 2, x1 - 1, y1 - 1, SHADE)
    box(im, x0 + 1, y0 + 2, x1 - 1, y1 - 2, BUTTON)
    text(im, font, x0 + (w - text_width(font, label)) // 2, y0 + 3, label, BLACK)


def banner(font):
    im = Image.new("RGBA", (440, 124), DESK)
    window(im, font, 8, 8, 432, 116, "BitBrain")
    logo = brain().resize((64, 64), Image.NEAREST)
    im.paste(logo, (26, 32), logo)
    text(im, font, 108, 30, "BitBrain", BLACK, 4, tight=True)
    text(im, font, 109, 64, "You direct. Your AI assistant drafts.", BLACK)
    text(im, font, 109, 75, "Aseprite keeps every pixel you approve.", BLACK)
    x = 108
    for i, label in enumerate(("Shape", "Colour", "Detail", "Variations", "Motion")):
        w = text_width(font, label) + 14
        button(im, font, x, 92, w, label)
        x += w + 9
        if i < 4:
            text(im, font, x - 8, 95, ">", SHADE)
    return im.resize((880, 248), Image.NEAREST)


def divider():
    """Aseprite's starting palette as a strip of swatches."""
    im = Image.new("RGBA", (400, 10), (0, 0, 0, 0))
    box(im, 7, 0, 393, 10, BLACK)
    for i, colour in enumerate(DB32):
        rgb = tuple(int(colour[k:k + 2], 16) for k in (0, 2, 4)) + (255,)
        box(im, 8 + i * 12, 1, 20 + i * 12, 9, rgb)
    return im.resize((800, 20), Image.NEAREST)


def checker(im, x0, y0, w, h):
    """The canvas background Aseprite shows behind transparent pixels."""
    for y in range(0, h, 8):
        for x in range(0, w, 8):
            shade = (128, 128, 128, 255) if (x // 8 + y // 8) % 2 == 0 else (192, 192, 192, 255)
            box(im, x0 + x, y0 + y, min(x0 + x + 8, x0 + w), min(y0 + y + 8, y0 + h), shade)


def stages(font, folder):
    """The same piece after each step, from PNGs exported out of Aseprite:
    shape.png, colour.png, detail.png and motion-1.png, motion-2.png, ..."""
    def art(name, scale):
        src = Image.open(os.path.join(folder, name)).convert("RGBA")
        return src.resize((src.width * scale, src.height * scale), Image.NEAREST)
    # motion-1.png, motion-2.png, ... in frame order (motion-10 after motion-9).
    numbered = (re.match(r"^motion-(\d+)\.png$", n) for n in os.listdir(folder))
    motion = [m.group(0) for m in sorted((m for m in numbered if m), key=lambda m: int(m.group(1)))]
    im = Image.new("RGBA", (400, 222), DESK)
    window(im, font, 4, 4, 396, 218, "A piece, step by step")
    x = 26
    for i, (name, label) in enumerate((("shape.png", "1 Shape"), ("colour.png", "2 Colour"), ("detail.png", "3 Detail"))):
        tile = art(name, 3)
        box(im, x - 1, 23, x + tile.width + 1, 25 + tile.height, BLACK)
        checker(im, x, 24, tile.width, tile.height)
        im.paste(tile, (x, 24), tile)
        text(im, font, x + (tile.width - text_width(font, label)) // 2, 126, label, BLACK)
        if i < 2:
            text(im, font, x + tile.width + 10, 68, ">", SHADE, 2)
        x += tile.width + 30
    # The motion's frames in a row under the stills: as large as fits, at most
    # twice the size, and only as many frames as the window has room for.
    frames = [art(name, 1) for name in motion]
    lines = ("4 Motion", "%d frames" % len(motion))
    left = 26 + max(text_width(font, line) for line in lines) + 14
    top, room_w, room_h = 146, 396 - left - 8, 218 - 146 - 6
    shown = frames
    scale = 1
    if frames:
        tw, th = frames[0].width, frames[0].height
        scale = max(1, min(2, room_h // th, (room_w - 6 * (len(frames) - 1)) // (tw * len(frames))))
        shown = frames[:max(1, (room_w + 6) // (tw * scale + 6))]
        middle = top + th * scale // 2
        text(im, font, 26, middle - 10, lines[0], BLACK)
        text(im, font, 26, middle + 2, lines[1] if len(shown) == len(frames) else "%d of %d" % (len(shown), len(frames)), BLACK)
    x = left
    for tile in shown:
        tile = tile.resize((tile.width * scale, tile.height * scale), Image.NEAREST)
        box(im, x - 1, top - 1, x + tile.width + 1, top + tile.height + 1, BLACK)
        checker(im, x, top, tile.width, tile.height)
        im.paste(tile, (x, top), tile)
        x += tile.width + 6
    return im.resize((800, 444), Image.NEAREST)


def showcase(font, folder):
    """An animated window showing one piece's steps, its motion playing on the right.
    Reads shape.png, colour.png, detail.png and run-1.png, run-2.png, ... from folder.
    Returns the frames at twice the size, ready for save_gif."""
    def art(name, scale):
        src = Image.open(os.path.join(folder, name)).convert("RGBA")
        return src.resize((src.width * scale, src.height * scale), Image.NEAREST)
    numbered = (re.match(r"^run-(\d+)\.png$", n) for n in os.listdir(folder))
    run = [m.group(0) for m in sorted((m for m in numbered if m), key=lambda m: int(m.group(1)))]
    still_size, big = 64, 128
    top, ground = 26, 26 + 128
    base = Image.new("RGBA", (420, 186), DESK)
    window(base, font, 4, 4, 416, 182, "A goblin, made with BitBrain")

    def tile(im, pic, x, y):
        box(im, x - 1, y - 1, x + pic.width + 1, y + pic.height + 1, BLACK)
        checker(im, x, y, pic.width, pic.height)
        im.paste(pic, (x, y), pic)

    def label(im, x, w, words):
        text(im, font, x + (w - text_width(font, words)) // 2, ground + 8, words, BLACK)

    x = 16
    for name, words in (("shape.png", "1 Shape"), ("colour.png", "2 Colour"), ("detail.png", "3 Detail")):
        tile(base, art(name, 2), x, ground - still_size)
        label(base, x, still_size, words)
        text(base, font, x + still_size + 7, ground - still_size // 2 - 6, ">", SHADE, 2)
        x += still_size + 22
    label(base, x, big, "4 Motion, %d frames" % len(run))
    frames = []
    for name in run:
        im = base.copy()
        tile(im, art(name, 4), x, top)
        frames.append(im.resize((im.width * 2, im.height * 2), Image.NEAREST))
    return frames


def save_gif(frames, path, ms):
    """Writes frames with an exact palette: these pictures use far fewer than 256 colours."""
    colours = sorted({c for f in frames for _, c in f.convert("RGB").getcolors(1 << 16)})
    if len(colours) > 256:
        raise ValueError("more than 256 colours")
    flat = [v for c in colours for v in c] + [0] * (768 - 3 * len(colours))
    holder = Image.new("P", (1, 1))
    holder.putpalette(flat)
    out = [f.convert("RGB").quantize(palette=holder, dither=Image.Dither.NONE) for f in frames]
    out[0].save(path, save_all=True, append_images=out[1:], duration=ms, loop=0, optimize=False, disposal=1)


def social(font):
    """1280 x 640, for the repository's social preview."""
    im = Image.new("RGBA", (320, 160), DESK)
    window(im, font, 10, 10, 310, 150, "BitBrain")
    logo = brain().resize((64, 64), Image.NEAREST)
    im.paste(logo, (30, 44), logo)
    text(im, font, 112, 44, "BitBrain", BLACK, 4, tight=True)
    text(im, font, 113, 80, "Human-directed, AI-assisted", BLACK)
    text(im, font, 113, 91, "pixel art and animation in Aseprite.", BLACK)
    x = 113
    for label in ("Ask", "Pick", "Edit", "Approve"):
        w = text_width(font, label) + 14
        button(im, font, x, 112, w, label)
        x += w + 5
    return im.resize((1280, 640), Image.NEAREST)


def main():
    font_path = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("ASEPRITE_FONT", "")
    os.makedirs(OUT, exist_ok=True)
    small = brain()
    small.save(os.path.join(OUT, "logo-16.png"))
    for size in (32, 64, 128, 256):
        small.resize((size, size), Image.NEAREST).save(os.path.join(OUT, "logo-%d.png" % size))
    for i, rule in enumerate(RULES):
        grid(rule).resize((48, 48), Image.NEAREST).save(os.path.join(OUT, "rule-%d.png" % (i + 1)))
    divider().save(os.path.join(OUT, "divider.png"))
    if not os.path.isfile(font_path):
        print("Logo written. Give the path to Aseprite's data/fonts/aseprite_font.png to draw the banner too.")
        return
    font = load_font(font_path)
    banner(font).save(os.path.join(OUT, "banner.png"))
    social(font).save(os.path.join(OUT, "social.png"))
    source = os.path.join(os.path.dirname(HERE), "docs", "media", "stages")
    if os.path.isfile(os.path.join(source, "detail.png")):
        stages(font, source).save(os.path.join(os.path.dirname(HERE), "docs", "media", "stages.png"))
    goblin = os.path.join(os.path.dirname(HERE), "docs", "media", "goblin")
    if os.path.isfile(os.path.join(goblin, "run-1.png")):
        # 8 frames a second, the speed the motion was asked for at.
        save_gif(showcase(font, goblin), os.path.join(os.path.dirname(HERE), "docs", "media", "showcase.gif"), 125)
    print("Logo, banner and social image written to", OUT)


if __name__ == "__main__":
    main()
