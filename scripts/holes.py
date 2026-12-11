#!/usr/bin/env python3
"""Zero-hole scan of one video file (for the upscaling pipeline on the GPU computer).

A file whose data was never completely written contains runs of zero bytes (2026-12-07: 4 of the 311
originals had such runs, and the restored episodes made from them are defective). Compressed video
never contains 256 KiB of consecutive zeros, so any run of that length is a hole.
Prints "OK", or "HOLES <n>: @<MiB>+<MiB>; ..." and exits 0 either way (exit 1 only if the file cannot be read).
Reads the whole file once (4 MiB chunks, 64 KiB blocks) — a few seconds per GB.

usage: python3 holes.py <file>
"""
import os
import sys

CHUNK, BLOCK, RUN = 4 << 20, 64 << 10, 256 << 10


def scan(path):
    size = os.path.getsize(path)
    holes, start, last_nz, pos = [], None, 0, 0
    with open(path, 'rb') as f:
        while pos < size:
            data = f.read(min(CHUNK, size - pos))
            if not data:
                break
            for off in range(0, len(data), BLOCK):
                blk = data[off:off + BLOCK]
                b = pos + off
                if blk.count(0) == len(blk):
                    if start is None:
                        start = last_nz
                else:
                    if start is not None:
                        end = b + (len(blk) - len(blk.lstrip(b'\0')))
                        if end - start >= RUN:
                            holes.append((start, end - start))
                        start = None
                    last_nz = b + len(blk.rstrip(b'\0'))
            pos += len(data)
    if start is not None and size - start >= RUN:
        holes.append((start, size - start))
    return size, holes


if '--unit-test' in sys.argv:  # synthetic file: a hole in the middle, one at the end, a short run below the threshold
    import tempfile
    body = bytearray(os.urandom(5 << 20))
    body[1 << 20:1 << 20 | (300 << 10)] = bytes(300 << 10)
    body[3 << 20:3 << 20 | (100 << 10)] = bytes(100 << 10)  # below the threshold: must not count
    body[-(400 << 10):] = bytes(400 << 10)
    with tempfile.NamedTemporaryFile(delete=False) as t:
        t.write(body)
        name = t.name
    size, holes = scan(name)
    os.remove(name)
    good = [h[1] for h in holes] == [300 << 10, 400 << 10]
    print('unit test', 'passed' if good else f'FAILED: {holes}')
    sys.exit(0 if good else 1)

try:
    size, holes = scan(sys.argv[1])
except OSError as e:
    print(f'UNREADABLE {e}')
    sys.exit(1)
print('OK' if not holes else 'HOLES %d: %s' % (len(holes), '; '.join('@%.0fMiB+%.1fMiB' % (o / 2 ** 20, l / 2 ** 20) for o, l in holes[:5])))
