"""Check native QEMU P6 screenshots of the 1280x800, 9x18 fbterm console."""
import argparse
from collections import Counter
from itertools import groupby
from pathlib import Path
import re
import struct


SLATE = (11, 17, 27)
WIDTH, HEIGHT, CELL = 1280, 800, 9
PIXEL = struct.Struct("3B")
SEPARATOR = rb"(?:\s|\#[^\n]*\n)+"
HEADER = re.compile(SEPARATOR.join([rb"P6", rb"(\d+)", rb"(\d+)", rb"255"]) + rb"(?:\r\n|\s)")


def near(a, b):
    return all(abs(x - y) <= 3 for x, y in zip(a, b))


def check_frame(path, require_rule):
    data = path.read_bytes()
    header = HEADER.match(data)
    if not header or tuple(map(int, header.groups())) != (WIDTH, HEIGHT):
        raise ValueError("expected 1280x800 P6 RGB, maxval 255")
    raster = memoryview(data)[header.end():]
    if len(raster) != WIDTH * HEIGHT * PIXEL.size:
        raise ValueError("incomplete PPM raster")
    histogram = Counter(PIXEL.iter_unpack(raster))
    background, count = histogram.most_common(1)[0]
    if not near(background, SLATE) or count <= WIDTH * HEIGHT // 2:
        raise ValueError(f"dominant background {background} ({count} pixels), expected slate")
    # These VGA fills produced the original hot-pink, bright green and gray bars.
    # Require a whole cell-width rectangle to distinguish a fill from glyph ink.
    vga = ((170, 0, 170), (255, 85, 255), (255, 0, 255), (85, 255, 85),
           (0, 255, 0), (85, 85, 85), (170, 170, 170), (192, 192, 192))
    for color in vga:
        if histogram[color] < CELL * 8:
            continue
        cell = bytes(color) * CELL
        for offset in re.finditer(cell, raster):
            i = offset.start()
            if i % 3 == 0 and i // 3 % WIDTH <= WIDTH - CELL and all(
                raster[i + dy*WIDTH*3:i + dy*WIDTH*3 + len(cell)] == cell
                for dy in range(1, 8)
            ):
                raise ValueError(f"VGA background block {color} at x={i//3%WIDTH} y={i//3//WIDTH}")
    # fbterm paints a 142x44 grid of 9x18 cells (1278x792 px) on the 1280x800
    # panel, leaving a uniform dark hardware margin at the right (2px) and the
    # bottom (8px). The whole bottom edge is therefore NOT background slate, so
    # the old "last two rows are pure background" test flagged every healthy
    # frame. Check the bottom two rows of the active cell grid instead, then
    # allow only dark margin pixels outside the grid and reject any bright glyph
    # ink that leaked into that strip (a genuine bottom crop).
    grid_w = WIDTH // CELL * CELL      # 142 * 9 = 1278
    grid_h = HEIGHT // 18 * 18         # 44 * 18 = 792

    def row_pixels(y):
        start = y * WIDTH * PIXEL.size
        return PIXEL.iter_unpack(raster[start:start + WIDTH * PIXEL.size])

    inside = 0
    for y in range(grid_h - 2, grid_h):
        for x, pixel in enumerate(row_pixels(y)):
            if x < grid_w and not near(pixel, background):
                inside += 1
    if inside:
        raise ValueError(f"{inside} non-background pixels in bottom two grid rows")
    leaked = 0
    for y in range(grid_h, HEIGHT):
        for pixel in row_pixels(y):
            if max(pixel) <= 20 or near(pixel, background):
                continue
            leaked += 1
    if leaked:
        raise ValueError(f"{leaked} foreground pixels in bottom hardware margin")

    # Rules occupy many adjacent cells of the same ink. Test each such span
    # separately so the gutter in the two-column layout is never counted as a gap.
    # A 9-pixel dash with one dark antialiased pixel still looks mostly solid.
    rules = 0
    for y in range(HEIGHT):
        start = y * WIDTH * 3
        row = list(PIXEL.iter_unpack(raster[start:start + WIDTH*3]))
        colors = Counter(row)
        del colors[background]
        if not colors:
            continue
        ink, n = colors.most_common(1)[0]
        if n < 16 * CELL // 2 or max(abs(a-b) for a, b in zip(ink, background)) < 32:
            continue
        cells = [row[x:x+CELL] for x in range(0, WIDTH-CELL+1, CELL)]
        for filled, group in groupby(enumerate(cells), key=lambda item: item[1].count(ink) > CELL // 2):
            if not filled:
                continue
            span = list(group)
            if len(span) < 16:
                continue
            # A sparkline, a badge or a thick progress bar may use the same
            # color over many cells. Separators have empty space on both sides.
            middle = (span[len(span)//2][0] * CELL + CELL//2) * 3
            if any(0 <= other_y < HEIGHT and
                   not near(PIXEL.unpack_from(raster, other_y*WIDTH*3 + middle), background)
                   for other_y in (y-4, y+4)):
                continue
            # The first and last cells can contain a border or a rounded end.
            channel = max(range(3), key=lambda c: abs(ink[c] - background[c]))
            min_contrast = abs(ink[channel] - background[channel]) * 0.65
            if any(abs(p[channel] - background[channel]) < min_contrast
                   for _, cell in span[1:-1] for p in cell):
                raise ValueError(f"interrupted horizontal rule at y={y}")
            rules += 1
    if require_rule and not rules:
        raise ValueError("no horizontal rule in the captured UI")
    return f"background={background} bottom=0 rule_spans={rules}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ppm", type=Path)
    parser.add_argument("--require-rule", action="store_true")
    args = parser.parse_args()
    try:
        print(check_frame(args.ppm, args.require_rule))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{args.ppm.name}: {error}\n")
