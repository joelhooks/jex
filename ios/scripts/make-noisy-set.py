#!/usr/bin/env python3
"""Make a held-out typing set (held-out/<lang>.tsv.gz format) from your own sentences, for
typing-gate.py with HEX_GATE_HELD_OUT pointing at OUTDIR.

  python3 -I scripts/make-noisy-set.py SENTENCES.txt OUTDIR [--scale 1.3] [--seed 7] [--repeat 3]

Each tap is sampled from per-key offsets and per-row spread measured on the English held-out set's
own taps (Android benchmark, en.tsv.gz: rows whose hit keys line up one to one with the reference),
times --scale (1.0 is that set's typist; above it is faster, sloppier thumbs). 2% of spaces are
missed. Sentences keep their case (each letter typed on its key, shift not modelled) and are stripped to letters, apostrophes and spaces; --repeat types each
one that many times with fresh noise. Keep personal sentences out of the repository."""
import argparse, gzip, random, re, statistics
from pathlib import Path

IOS = Path(__file__).resolve().parents[1]
HELD = IOS.parent / 'android/benchmark/typing/held-out/en.tsv.gz'
ROWS = ['qwertyuiop', 'asdfghjkl', 'zxcvbnm']
ROW_Y, PITCH, TOP = [66.5, 122.5, 178.5], 39.5, 44.5
SPACE = (64.76, 212.0, 238.34, 45.0)
KEYS = {c: (201 + (i - (len(r) - 1) / 2) * PITCH, ROW_Y[n], n) for n, r in enumerate(ROWS) for i, c in enumerate(r)}


def hit(x, y):
    if y >= ROW_Y[2] + 28:
        return 'space' if SPACE[0] <= x < SPACE[0] + SPACE[2] else None
    row = 0 if y < ROW_Y[0] + 28 else 1 if y < ROW_Y[1] + 28 else 2
    letters = ROWS[row]
    xs = [KEYS[c][0] for c in letters]
    if row == 2 and (x < xs[0] - PITCH / 2 or x >= xs[-1] + PITCH / 2):
        return None
    return min(letters, key=lambda c: abs(KEYS[c][0] - x))


def measure():
    dx, dy, rows, spaces = {}, {}, {0: ([], []), 1: ([], []), 2: ([], [])}, ([], [])
    with gzip.open(HELD, 'rt', encoding='utf-8') as f:
        for line in f:
            _, _, ref, typed, taps = line.rstrip('\n').split('\t')
            pts = [tuple(map(float, t.split(','))) for t in taps.split()]
            want = ref.lower() + ' '
            if len(want) != len(pts) or len(typed) != len(pts):
                continue
            for ch, (x, y) in zip(want, pts):
                if ch == ' ':
                    spaces[0].append(x); spaces[1].append(y)
                elif ch in KEYS:
                    cx, cy, r = KEYS[ch.lower()]
                    dx.setdefault(ch, []).append(x - cx); dy.setdefault(ch, []).append(y - cy)
                    rows[r][0].append(x - cx); rows[r][1].append(y - cy)
    off = {c: (statistics.mean(dx[c]), statistics.mean(dy[c])) for c in dx}
    sd = {r: (statistics.pstdev(v[0]), statistics.pstdev(v[1])) for r, v in rows.items()}
    space = (statistics.mean(spaces[0]), statistics.mean(spaces[1]), statistics.pstdev(spaces[0]), statistics.pstdev(spaces[1]))
    return off, sd, space


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('sentences'); ap.add_argument('outdir')
    ap.add_argument('--scale', type=float, default=1.0); ap.add_argument('--seed', type=int, default=7)
    ap.add_argument('--repeat', type=int, default=1)
    ap.add_argument('--skip-apostrophes', action='store_true',
                    help="type words without their apostrophes (dont for don't), as many people do")
    a = ap.parse_args()
    off, sd, space = measure()
    rng = random.Random(a.seed)
    out = Path(a.outdir); out.mkdir(parents=True, exist_ok=True)
    lines = []
    texts = [re.sub(r"[^A-Za-z' ]", '', s).split() for s in Path(a.sentences).read_text().splitlines()]
    n = 0
    for rep in range(a.repeat):
        for ws in texts:
            if not ws:
                continue
            ref = ' '.join(ws)
            taps, typed = [], []
            for i, w in enumerate(ws):
                for ch in w:
                    if ch == "'":
                        if not a.skip_apostrophes:
                            taps.append((0.0, 0.0)); typed.append("'")
                        continue
                    cx, cy, r = KEYS[ch.lower()]
                    ox, oy = off.get(ch, (0.0, 0.0))
                    for _ in range(20):
                        x = rng.gauss(cx + ox, sd[r][0] * a.scale); y = max(rng.gauss(cy + oy, sd[r][1] * a.scale), TOP)
                        k = hit(x, y)
                        if k is not None:
                            break
                    else:
                        x, y, k = cx, cy, ch
                    taps.append((x, y)); typed.append(' ' if k == 'space' else k)
                if i < len(ws) - 1 and rng.random() < 0.02:
                    continue
                for _ in range(20):
                    x, y = rng.gauss(space[0], space[2] * a.scale), rng.gauss(space[1], space[3] * a.scale)
                    k = hit(x, y)
                    if k is not None:
                        break
                taps.append((x, y)); typed.append(' ' if k == 'space' else k)
            n += 1
            lines.append(f"{n}\tlocal\t{ref}\t{''.join(typed)}\t{' '.join(f'{x:.2f},{y:.2f}' for x, y in taps)}")
    with gzip.open(out / 'en.tsv.gz', 'wt', encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')
    raw = sum(r != t.strip() for r, t in ((l.split('\t')[2], l.split('\t')[3]) for l in lines))
    print(f'{n} sentences, {raw} with at least one wrong key, scale {a.scale}')


main()
