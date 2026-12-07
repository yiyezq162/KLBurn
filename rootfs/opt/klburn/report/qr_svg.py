#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Pure-Python ISO/IEC 18004 QR Code SVG generator (Byte mode, ECC Level M/L, Versions 1-15).

Zero external dependencies. Produces a compact self-contained inline <svg> using a
single <path> element with crisp rendering in browsers and WeasyPrint PDF.
"""

# GF(256) with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11d)
_EXP = [0] * 512
_LOG = [0] * 256
_x = 1
for _i in range(255):
    _EXP[_i] = _x
    _LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _EXP[_i] = _EXP[_i - 255]


def _gf_mul(a, b):
    return 0 if (a == 0 or b == 0) else _EXP[_LOG[a] + _LOG[b]]


def _rs_gen_poly(degree):
    poly = [1]
    for i in range(degree):
        nxt = [0] * (len(poly) + 1)
        factor = _EXP[i]
        for j, coef in enumerate(poly):
            nxt[j] ^= coef
            nxt[j + 1] ^= _gf_mul(coef, factor)
        poly = nxt
    return poly


def _rs_encode(data, ec_len):
    gen = _rs_gen_poly(ec_len)
    rem = list(data) + [0] * ec_len
    for i in range(len(data)):
        coef = rem[i]
        if coef != 0:
            for j in range(1, len(gen)):
                rem[i + j] ^= _gf_mul(gen[j], coef)
    return rem[len(data):]


# Alignment pattern center coordinates for versions 1..15 (ISO/IEC 18004 Table E.1)
_ALIGN = {
    1: [],
    2: [6, 18],
    3: [6, 22],
    4: [6, 26],
    5: [6, 30],
    6: [6, 34],
    7: [6, 22, 38],
    8: [6, 24, 42],
    9: [6, 26, 46],
    10: [6, 28, 50],
    11: [6, 30, 54],
    12: [6, 32, 58],
    13: [6, 34, 62],
    14: [6, 26, 46, 66],
    15: [6, 26, 48, 70],
}

# Version EC table for Level M (format indicator 0b00):
# version: (total_data_codewords, ec_per_block, [(num_blocks, data_codewords_per_block), ...])
_EC_M = {
    1:  (16,  10, [(1, 16)]),
    2:  (28,  16, [(1, 28)]),
    3:  (44,  26, [(1, 44)]),
    4:  (64,  18, [(2, 32)]),
    5:  (86,  24, [(2, 43)]),
    6:  (108, 16, [(4, 27)]),
    7:  (124, 18, [(4, 31)]),
    8:  (154, 22, [(2, 38), (2, 39)]),
    9:  (182, 22, [(3, 36), (2, 37)]),
    10: (216, 26, [(4, 43), (1, 44)]),
    11: (254, 30, [(1, 50), (4, 51)]),
    12: (290, 22, [(6, 36), (2, 37)]),
    13: (334, 22, [(8, 37), (1, 38)]),
    14: (365, 24, [(4, 40), (5, 41)]),
    15: (415, 24, [(5, 41), (5, 42)]),
}

# Level L fallback (format indicator 0b01) for very long URLs (up to 520 bytes)
_EC_L = {
    15: (523, 22, [(5, 87), (1, 88)]),
}


def _bch_format(ec_bits, mask):
    data = (ec_bits << 3) | mask
    rem = data << 10
    for i in range(14, 9, -1):
        if rem & (1 << i):
            rem ^= 0x537 << (i - 10)
    return ((data << 10) | rem) ^ 0x5412


def _bch_version(version):
    rem = version << 12
    for i in range(17, 11, -1):
        if rem & (1 << i):
            rem ^= 0x1F25 << (i - 12)
    return (version << 12) | rem


def _pick_version(nbytes):
    for ver in range(1, 16):
        total_cw = _EC_M[ver][0]
        hdr_bits = 4 + (8 if ver <= 9 else 16)
        if hdr_bits + nbytes * 8 <= total_cw * 8:
            return ver, 0b00, _EC_M[ver]
    if 4 + 16 + nbytes * 8 <= _EC_L[15][0] * 8:
        return 15, 0b01, _EC_L[15]
    raise ValueError("QR payload too long: %d bytes" % nbytes)


def _encode_codewords(payload_bytes, ver, ec_spec):
    total_cw, ec_per_blk, groups = ec_spec
    bits = []

    def push(val, n):
        for i in range(n - 1, -1, -1):
            bits.append((val >> i) & 1)

    push(0b0100, 4)  # Byte mode
    push(len(payload_bytes), 8 if ver <= 9 else 16)
    for b in payload_bytes:
        push(b, 8)

    cap_bits = total_cw * 8
    term = min(4, cap_bits - len(bits))
    push(0, term)
    while len(bits) % 8 != 0:
        bits.append(0)

    cw = []
    for i in range(0, len(bits), 8):
        v = 0
        for b in bits[i:i + 8]:
            v = (v << 1) | b
        cw.append(v)

    pad = (0xEC, 0x11)
    pi = 0
    while len(cw) < total_cw:
        cw.append(pad[pi])
        pi ^= 1

    data_blocks = []
    ec_blocks = []
    pos = 0
    for count, size in groups:
        for _ in range(count):
            blk = cw[pos:pos + size]
            pos += size
            data_blocks.append(blk)
            ec_blocks.append(_rs_encode(blk, ec_per_blk))

    out = []
    max_d = max(len(b) for b in data_blocks)
    for i in range(max_d):
        for b in data_blocks:
            if i < len(b):
                out.append(b[i])
    for i in range(ec_per_blk):
        for b in ec_blocks:
            out.append(b[i])
    return out


def _make_base_matrix(ver):
    size = 17 + 4 * ver
    grid = [[None] * size for _ in range(size)]
    func = [[False] * size for _ in range(size)]

    def set_fn(r, c, val):
        if 0 <= r < size and 0 <= c < size:
            grid[r][c] = bool(val)
            func[r][c] = True

    def finder(r0, c0):
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = r0 + dr, c0 + dc
                if 0 <= r < size and 0 <= c < size:
                    inside = (0 <= dr <= 6 and 0 <= dc <= 6)
                    dark = inside and (
                        dr in (0, 6) or dc in (0, 6) or (2 <= dr <= 4 and 2 <= dc <= 4)
                    )
                    set_fn(r, c, dark)

    finder(0, 0)
    finder(0, size - 7)
    finder(size - 7, 0)

    # Alignment patterns
    centers = _ALIGN[ver]
    for r0 in centers:
        for c0 in centers:
            if func[r0][c0]:
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    dark = (max(abs(dr), abs(dc)) != 1)
                    set_fn(r0 + dr, c0 + dc, dark)

    # Timing patterns
    for i in range(8, size - 8):
        if not func[6][i]:
            set_fn(6, i, i % 2 == 0)
        if not func[i][6]:
            set_fn(i, 6, i % 2 == 0)

    # Dark module
    set_fn(size - 8, 8, True)

    # Reserve format info areas
    for i in range(9):
        if not func[8][i]:
            set_fn(8, i, False)
        if not func[i][8]:
            set_fn(i, 8, False)
    for i in range(8):
        set_fn(8, size - 1 - i, False)
        set_fn(size - 1 - i, 8, False)

    # Version info (ver >= 7)
    if ver >= 7:
        vbits = _bch_version(ver)
        for i in range(18):
            bit = bool((vbits >> i) & 1)
            r = i // 3
            c = size - 11 + (i % 3)
            set_fn(r, c, bit)
            set_fn(c, r, bit)

    return size, grid, func


def _place_data(size, grid, func, codewords):
    bits = []
    for byte in codewords:
        for i in range(7, -1, -1):
            bits.append(bool((byte >> i) & 1))

    bi = 0
    up = True
    col = size - 1
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if up else range(size)
        for r in rows:
            for c in (col, col - 1):
                if not func[r][c]:
                    grid[r][c] = bits[bi] if bi < len(bits) else False
                    bi += 1
        up = not up
        col -= 2


def _mask_fn(mask, r, c):
    if mask == 0:
        return (r + c) % 2 == 0
    if mask == 1:
        return r % 2 == 0
    if mask == 2:
        return c % 3 == 0
    if mask == 3:
        return (r + c) % 3 == 0
    if mask == 4:
        return ((r // 2) + (c // 3)) % 2 == 0
    if mask == 5:
        return ((r * c) % 2) + ((r * c) % 3) == 0
    if mask == 6:
        return (((r * c) % 2) + ((r * c) % 3)) % 2 == 0
    return (((r + c) % 2) + ((r * c) % 3)) % 2 == 0


def _write_format(size, grid, ec_bits, mask):
    fbits = _bch_format(ec_bits, mask)
    for i in range(6):
        bit = bool((fbits >> i) & 1)
        grid[i][8] = bit
        grid[8][size - 1 - i] = bit
    grid[7][8] = bool((fbits >> 6) & 1)
    grid[8][size - 7] = bool((fbits >> 6) & 1)
    grid[8][8] = bool((fbits >> 7) & 1)
    grid[8][size - 8] = bool((fbits >> 7) & 1)
    grid[8][7] = bool((fbits >> 8) & 1)
    grid[size - 7][8] = bool((fbits >> 8) & 1)
    for i in range(9, 15):
        bit = bool((fbits >> i) & 1)
        grid[8][14 - i] = bit
        grid[size - 15 + i][8] = bit


def _penalty(size, grid):
    score = 0
    # Rule 1: runs of 5+ same color
    for r in range(size):
        run_c, run_n = grid[r][0], 1
        for c in range(1, size):
            if grid[r][c] == run_c:
                run_n += 1
            else:
                if run_n >= 5:
                    score += run_n - 2
                run_c, run_n = grid[r][c], 1
        if run_n >= 5:
            score += run_n - 2
    for c in range(size):
        run_c, run_n = grid[0][c], 1
        for r in range(1, size):
            if grid[r][c] == run_c:
                run_n += 1
            else:
                if run_n >= 5:
                    score += run_n - 2
                run_c, run_n = grid[r][c], 1
        if run_n >= 5:
            score += run_n - 2
    # Rule 2: 2x2 blocks
    for r in range(size - 1):
        for c in range(size - 1):
            v = grid[r][c]
            if v == grid[r][c + 1] == grid[r + 1][c] == grid[r + 1][c + 1]:
                score += 3
    # Rule 4: dark/light balance
    dark = sum(1 for r in range(size) for c in range(size) if grid[r][c])
    pct = (dark * 100) // (size * size)
    score += (abs(pct - 50) // 5) * 10
    return score


def qr_matrix(text):
    """Return a 2D list[list[bool]] QR matrix for UTF-8 text."""
    payload = text.encode("utf-8")
    ver, ec_bits, ec_spec = _pick_version(len(payload))
    codewords = _encode_codewords(payload, ver, ec_spec)
    size, base, func = _make_base_matrix(ver)
    _place_data(size, base, func, codewords)

    best_grid = None
    best_score = None
    for mask in range(8):
        cand = [row[:] for row in base]
        for r in range(size):
            for c in range(size):
                if not func[r][c] and _mask_fn(mask, r, c):
                    cand[r][c] = not cand[r][c]
        _write_format(size, cand, ec_bits, mask)
        sc = _penalty(size, cand)
        if best_score is None or sc < best_score:
            best_score = sc
            best_grid = cand
    return best_grid


def qr_svg(text, px=96, border=2, fg="#0f172a", bg="#ffffff"):
    """Render UTF-8 text as a self-contained inline <svg> QR code."""
    if not text:
        return ""
    mat = qr_matrix(text)
    n = len(mat)
    total = n + border * 2
    cmds = []
    for r, row in enumerate(mat):
        c = 0
        while c < n:
            if row[c]:
                start = c
                while c < n and row[c]:
                    c += 1
                cmds.append("M%d %dh%dv1h-%dz" % (start + border, r + border, c - start, c - start))
            else:
                c += 1
    return (
        '<svg class="qr-svg" xmlns="http://www.w3.org/2000/svg" '
        'viewBox="0 0 %d %d" width="%d" height="%d" shape-rendering="crispEdges" '
        'role="img" aria-label="QR Code">'
        '<rect width="%d" height="%d" fill="%s"/>'
        '<path d="%s" fill="%s"/></svg>'
        % (total, total, px, px, total, total, bg, "".join(cmds), fg)
    )
