#!/usr/bin/env python3
"""
Generates a crisp 1024x1024 PNG AppIcon for Lotus Download using pure Python stdlib (zlib + struct).
Design: Deep indigo-to-teal modern Apple-style gradient background with a geometric lotus silhouette
and clean downward download chevron.
"""

import math
import os
import struct
import zlib


def make_png(width: int, height: int, rgba_rows: bytearray) -> bytes:
    def chunk(chunk_type: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)  # Filter type 0 (None)
        raw.extend(rgba_rows[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw), level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = max(0.0, min(1.0, (x - edge0) / (edge1 - edge0)))
    return t * t * (3.0 - 2.0 * t)


def petal_sdf(x: float, y: float, angle: float, length: float, width: float) -> float:
    ca = math.cos(angle)
    sa = math.sin(angle)
    rx = x * ca + y * sa
    ry = -x * sa + y * ca
    # Pointed teardrop/lotus petal oriented upward along -ry
    ny = -ry / length
    if ny < 0.0 or ny > 1.0:
        # Distance to endpoints
        dx = rx
        dy = -ry if ny < 0.0 else (-ry - length)
        return math.hypot(dx, dy)
    # Half-width profile along petal length
    half_w = width * math.sin(math.pi * (ny ** 0.72))
    return abs(rx) - half_w


def sd_segment(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> float:
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    h = max(0.0, min(1.0, (pax * bax + pay * bay) / (bax * bax + bay * bay)))
    return math.hypot(pax - bax * h, pay - bay * h)


def generate_icon(output_path: str, size: int = 1024):
    buf = bytearray(size * size * 4)
    inv = 1.0 / size

    for y in range(size):
        ny = y * inv
        cy = (ny - 0.5) * 2.0
        row_offset = y * size * 4
        for x in range(size):
            nx = x * inv
            cx = (nx - 0.5) * 2.0

            # Background rich diagonal gradient: deep twilight navy -> ocean teal
            t = max(0.0, min(1.0, 0.55 * ny + 0.45 * nx))
            r = 14.0 * (1.0 - t) + 14.0 * t
            g = 24.0 * (1.0 - t) + 122.0 * t
            b = 62.0 * (1.0 - t) + 168.0 * t

            # Subtle top-left radial glow
            glow = math.exp(-((cx + 0.35) ** 2 + (cy + 0.45) ** 2) * 1.8)
            r += 46.0 * glow
            g += 92.0 * glow
            b += 118.0 * glow

            # Geometric 5-petal lotus centered slightly above bottom
            lx = cx
            ly = cy - 0.24
            d_center = petal_sdf(lx, ly, 0.0, 0.72, 0.20)
            d_l1 = petal_sdf(lx, ly, -0.52, 0.64, 0.175)
            d_r1 = petal_sdf(lx, ly, 0.52, 0.64, 0.175)
            d_l2 = petal_sdf(lx, ly, -1.02, 0.50, 0.145)
            d_r2 = petal_sdf(lx, ly, 1.02, 0.50, 0.145)

            d_outer = min(d_l2, d_r2)
            d_mid = min(d_l1, d_r1)

            aa = 0.008
            # Outer petals (translucent aqua-white)
            a_outer = 1.0 - smoothstep(-aa, aa, d_outer)
            if a_outer > 0.0:
                alpha = a_outer * 0.68
                r = r * (1.0 - alpha) + 170.0 * alpha
                g = g * (1.0 - alpha) + 238.0 * alpha
                b = b * (1.0 - alpha) + 250.0 * alpha

            # Mid petals (bright soft white-cyan)
            a_mid = 1.0 - smoothstep(-aa, aa, d_mid)
            if a_mid > 0.0:
                alpha = a_mid * 0.85
                r = r * (1.0 - alpha) + 224.0 * alpha
                g = g * (1.0 - alpha) + 248.0 * alpha
                b = b * (1.0 - alpha) + 255.0 * alpha

            # Center petal (pure luminous white)
            a_center = 1.0 - smoothstep(-aa, aa, d_center)
            if a_center > 0.0:
                alpha = a_center * 0.96
                r = r * (1.0 - alpha) + 255.0 * alpha
                g = g * (1.0 - alpha) + 255.0 * alpha
                b = b * (1.0 - alpha) + 255.0 * alpha

            # Subtle base reflection arc under lotus
            d_base = sd_segment(cx, cy, -0.34, 0.42, 0.34, 0.42) - 0.028
            a_base = 1.0 - smoothstep(-aa, aa, d_base)
            if a_base > 0.0:
                alpha = a_base * 0.88
                r = r * (1.0 - alpha) + 110.0 * alpha
                g = g * (1.0 - alpha) + 232.0 * alpha
                b = b * (1.0 - alpha) + 245.0 * alpha

            # Crisp downward arrow carved inside center petal
            d_shaft = sd_segment(cx, cy, 0.0, -0.26, 0.0, 0.10) - 0.032
            d_left = sd_segment(cx, cy, -0.13, -0.02, 0.0, 0.12) - 0.030
            d_right = sd_segment(cx, cy, 0.13, -0.02, 0.0, 0.12) - 0.030
            d_arrow = min(d_shaft, d_left, d_right)
            a_arrow = 1.0 - smoothstep(-aa, aa, d_arrow)
            if a_arrow > 0.0:
                r = r * (1.0 - a_arrow) + 14.0 * a_arrow
                g = g * (1.0 - a_arrow) + 74.0 * a_arrow
                b = b * (1.0 - a_arrow) + 128.0 * a_arrow

            idx = row_offset + x * 4
            buf[idx] = max(0, min(255, int(r)))
            buf[idx + 1] = max(0, min(255, int(g)))
            buf[idx + 2] = max(0, min(255, int(b)))
            buf[idx + 3] = 255

    os.makedirs(os.path.dirname(output_path), exist_ok=True)
    with open(output_path, "wb") as f:
        f.write(make_png(size, size, buf))
    print(f"Generated {output_path} ({size}x{size})")


if __name__ == "__main__":
    generate_icon("Sources/App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png", 1024)
