"""Removes all metadata from PNG files (EXIF, text, color profile, dates).
Keeps only the image data. Usage: python3 scripts/strip-png-metadata.py docs/*.png"""
import struct, sys, zlib
KEEP = {b"IHDR", b"PLTE", b"tRNS", b"IDAT", b"IEND"}
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", path
    pos, out, seen = 8, [data[:8]], []
    while pos < len(data):
        length, = struct.unpack(">I", data[pos:pos+4])
        ctype = data[pos+4:pos+8]
        chunk = data[pos:pos+12+length]
        seen.append(ctype.decode())
        if ctype in KEEP:
            out.append(chunk)
        pos += 12 + length
    open(path, "wb").write(b"".join(out))
    print(path, "before:", sorted(set(seen)))
