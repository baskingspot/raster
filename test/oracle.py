"""python3 test/oracle.py [--samples 32 [--growing] | --glyph]

Compare every pixel with both exact area and horizontal midpoint sampling.
Exit nonzero for deviations from the chosen contract (default: exact area).
Either nearest byte is legal at an exact half. Never pick the more forgiving
contract per pixel. Coordinates in case dumps are mask-relative 1/256 pixels.
"""
import argparse
from collections import Counter
import ctypes as c
from fractions import Fraction as Q
from itertools import combinations, pairwise
from pathlib import Path
from random import Random
import subprocess
import tempfile


SIDE = 3
UNIT = 256
GRID = range(0, SIDE * UNIT + 1, UNIT)
RULES = ('nonzero', 'even_odd')


def box(x, y, right, bottom):
    return [(x, y), (right, y), (right, bottom), (x, bottom)]


def cases():
    square = box(0, 0, 256, 256)
    # Winding 2 over 1/4 pixel and 3 over 1/2 pixel: signed area 2.
    wide = box(0, 0, 192, 256)
    yield 'overlap', [wide, wide, box(32, 0, 160, 256)]
    yield 'hole', [square, box(64, 64, 192, 192)[::-1]]
    yield 'nested', [square, box(64, 64, 192, 192)]
    yield 'retrace', [square, square[::-1]]
    yield 'spur', [square + [(96, 120), (96, 120), (0, 256)]]
    yield 'bow', [[(0, 0), (256, 256), (0, 256), (256, 0)]]
    yield 'concurrent', [[(0, y), (768, 768 - y), (768, y), (0, 768 - y)]
                         for y in (0, 128, 256)]
    yield 'clip', [box(-256, -256, 1024, 1024), box(-1, 129, 513, 900)[::-1]]
    yield 'sliver', [box(-10, 1, 770, 3)]
    yield 'midpoint', [box(0, 4, 256, 5), box(256, 3, 512, 4)]
    yield 'diagonal', [[(-256, -255), (1024, 1023), (1024, 1025)]]
    yield 'tie', [[(0, 0), (256, 0), (0, 256)]]
    rng = Random(0x6B895DF)
    for i in range(128):
        # Alternate general crossings with near-coincident, oppositely wound
        # copies and vertices clustered around grid lines and strip centers.
        def coord():
            if i % 2:
                return rng.choice(GRID) + rng.choice((-4, -1, 0, 1, 3, 4, 5))
            return rng.randrange(-256, 1025)

        path = [(coord(), coord()) for _ in range(7)]
        other = [(x + 1, y - 1) for x, y in reversed(path)] if i % 4 < 2 else [
            (coord(), coord()) for _ in range(4)]
        yield f'generated-{i}', [path, other]


def lines(paths, horizontal):
    # The independent variable is x for true area and y for sampled area.
    for path in paths:
        for (a, b), (u, v) in pairwise(path + path[:1]):
            if horizontal:
                a, b, u, v = b, a, v, u
            if a != u:
                slope = Q(v - b, u - a)
                yield min(a, u), max(a, u), slope, b - slope * a, 1 if a < u else -1


def cuts(edges):
    # Within each open slab, active edges, their order and their positions
    # relative to pixel boundaries are fixed. Each filled length is affine,
    # so its value at the slab center times slab width is the exact integral.
    events = set(GRID)
    for lo, hi, m, b, _ in edges:
        events.update((lo, hi))
        if m:
            events.update((y - b) / m for y in GRID if lo < (y - b) / m < hi)
    for (lo, hi, m, b, _), (start, end, n, d, _) in combinations(edges, 2):
        if m != n:
            x = (d - b) / (m - n)
            if max(lo, start) < x < min(hi, end):
                events.add(x)
    return sorted(x for x in events if 0 <= x <= GRID[-1])


def coverage(paths, samples=0):
    edges = list(lines(paths, horizontal=bool(samples)))
    if samples:
        step = Q(UNIT, samples)
        slabs = ((i * step, (i + 1) * step) for i in range(SIDE * samples))
    else:
        slabs = pairwise(cuts(edges))
    areas = [[Q(0)] * (SIDE * SIDE) for _ in RULES]
    for a, b in slabs:
        center = Q(a + b, 2)
        index = center // UNIT
        crossings = sorted((m * center + c, sign) for lo, hi, m, c, sign in edges
                           if lo <= center < hi)
        winding = 0
        previous = 0
        for pos, delta in crossings:
            # Coincident crossings contribute zero width between updates.
            if winding and pos > previous:
                for j, low in enumerate(GRID[:-1]):
                    length = min(pos, low + UNIT) - max(previous, low)
                    if length > 0:
                        pixel = index * SIDE + j if samples else j * SIDE + index
                        area = (b - a) * length
                        areas[0][pixel] += area
                        if winding % 2:
                            areas[1][pixel] += area
            winding += delta
            previous = pos
        assert winding == 0
    return [[area * 255 / UNIT**2 for area in row] for row in areas]


def nearest(value):
    low = value // 1
    remainder = value - low
    return (low + (remainder > Q(1, 2)), low + (remainder >= Q(1, 2)))


def controls():
    fixtures = dict(cases())
    for name, expected in [('overlap', (191, 128)), ('hole', (191, 191)),
                           ('nested', (255, 191)), ('retrace', (0, 0)), ('spur', (255, 255)),
                           ('bow', (128, 128)), ('tie', (128, 128)), ('sliver', (2, 2))]:
        assert tuple(nearest(row[0])[1] for row in coverage(fixtures[name])) == expected
    assert nearest(Q(255, 2)) == (127, 128)
    assert coverage(fixtures['sliver'], 32)[0][0] == 0
    # Folding the signed integral once per pixel loses where winding was 2.
    signed = sum(x * v - y * u for p in fixtures['overlap']
                 for (x, y), (u, v) in pairwise(p + p[:1]))
    total = abs(Q(signed, 2 * UNIT**2))
    naive = (min(total, 1), 1 - abs(total % 2 - 1))
    assert tuple(nearest(255 * a)[1] for a in naive) == (255, 0)


class Vertex(c.Structure):
    _fields_ = [('x', c.c_float), ('y', c.c_float), ('start', c.c_uint8)]


def build(root, library):
    subprocess.run(['zig', 'build-lib', '-dynamic', '-O', 'ReleaseSafe', '--dep', 'raster',
                    f'-Mroot={Path(__file__).with_suffix(".zig")}', '-O', 'ReleaseSafe',
                    f'-Mraster={root}', f'-femit-bin={library}'], check=True)
    paint = c.CDLL(str(library)).paint
    paint.argtypes = [c.POINTER(Vertex), c.c_size_t, c.c_uint8, c.POINTER(c.c_uint8),
                      c.c_size_t, c.c_int32, c.c_int32]
    paint.restype = c.c_bool
    return paint


def check(paint, samples, glyph, growing):
    labels = ('glyph',) if glyph else RULES
    counts = Counter()
    worst = {}
    for name, paths in cases():
        exact = coverage(paths)
        sampled = coverage(paths, samples or 32)
        for left, top in [(0, 0), (-32768, 32768)]:
            vertices = [Vertex(left + x / UNIT, top + y / UNIT, i == 0)
                        for path in paths for i, (x, y) in enumerate(path)]
            data = (Vertex * len(vertices))(*vertices)
            for rule, label in enumerate(labels):
                pixels = (c.c_uint8 * (SIDE * SIDE))(*([165] * (SIDE * SIDE)))
                if not paint(data, len(data), 2 if glyph else rule + 4 * growing, pixels, SIDE, left, top):
                    raise ValueError((name, label, left, top, paths))
                if name == 'overlap' and left == 0:
                    print(f'overlap {label}: got={pixels[0]} exact={nearest(exact[rule][0])} '
                          f'signed={(255, 0)[rule]}')
                for i, got in enumerate(pixels):
                    true, strip = exact[rule][i], sampled[rule][i]
                    counts[label, 'pixels'] += 1
                    if got not in nearest(true) and got not in nearest(strip):
                        counts[label, 'neither'] += 1
                    for model, value in [('exact', true), ('sampled', strip)]:
                        lo, hi = nearest(value)
                        counts[label, model, 'ties'] += lo != hi
                        error = max(lo - got, got - hi, 0)
                        if not error:
                            continue
                        counts[label, model] += 1
                        if error > worst.get((label, model), (0,))[0]:
                            detail = (f'{name} origin={(left, top)} pixel={(i % SIDE, i // SIDE)} '
                                      f'got={got} exact={true} sampled={strip} paths/256={paths}')
                            worst[label, model] = error, detail
    contract = 'sampled' if samples else 'exact'
    print(f'contract={contract} strips={samples or 32} mask={SIDE}x{SIDE}')
    for label in labels:
        print(label, 'outside both models:', counts[label, 'neither'])
        for model in ('exact', 'sampled'):
            print(label, model, f'misses={counts[label, model]}/{counts[label, "pixels"]}',
                  f'ties={counts[label, model, "ties"]}')
            if (label, model) in worst:
                error, detail = worst[label, model]
                print(f'  worst={error} A8 {detail}')
    return any(counts[label, contract] for label in labels)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--samples', type=int, default=0)
    mode.add_argument('--glyph', action='store_true', help='require analytic nonzero glyph coverage')
    parser.add_argument('--growing', action='store_true', help='fill with a GrowingScratch')
    args = parser.parse_args()
    if args.samples < 0:
        parser.error('negative sample count')
    controls()
    with tempfile.TemporaryDirectory() as directory:
        paint = build(Path(__file__).parent.parent / 'src/root.zig', Path(directory) / 'oracle.so')
        raise SystemExit(check(paint, args.samples, args.glyph, args.growing))
