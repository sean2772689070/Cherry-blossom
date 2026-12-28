import math
import struct
import sys
import zlib
from pathlib import Path


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def mix(first, second, amount):
    return [round(a + (b - a) * amount) for a, b in zip(first, second)]


def coverage(distance):
    return max(0, min(1, (1.0 - distance) * 18))


def icon(size):
    output = bytearray()
    angles = [math.radians(72 * i - 90) for i in range(5)]
    petals = [(math.cos(a), math.sin(a)) for a in angles]
    for row in range(size):
        output.append(0)
        for column in range(size):
            x = (column + .5) / size * 2 - 1
            y = (row + .5) / size * 2 - 1
            curve = math.hypot(max(0, abs(x) - .60), max(0, abs(y) - .58)) - .255
            alpha = max(0, min(255, round((0.005 - curve) * size * 145)))
            glow = max(0, 1 - math.hypot(x + .28, y + .37))
            color = mix((28, 26, 47), (83, 48, 80), glow * .85)
            for dx, dy in petals:
                outward = x * dx + y * dy
                across = x * -dy + y * dx
                density = math.hypot((outward - .315) / .255, across / .151)
                notch = math.hypot((outward - .568) / .078, across / .041)
                shape = min(coverage(density), 1 - coverage(notch))
                warmth = max(0, min(1, (outward - .09) / .50))
                pigment = mix((216, 86, 135), (255, 186, 199), warmth)
                color = mix(color, pigment, shape)
            center = math.hypot(x / .102, y / .102)
            color = mix(color, (255, 222, 179), coverage(center))
            pupil = math.hypot((x + .013) / .033, (y + .015) / .034)
            color = mix(color, (255, 245, 217), coverage(pupil))
            output.extend((*color, alpha))
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(output, 8)) + chunk(b"IEND", b"")


Path(sys.argv[1]).write_bytes(icon(int(sys.argv[2])))
