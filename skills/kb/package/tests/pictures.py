"""Small real files for the tests, built here: no binary in the repository."""

import struct
import zlib


def png(width: int = 40, height: int = 30, seed: int = 0, pad: int = 0) -> bytes:
    """A valid PNG; ``pad`` more bytes of text make it heavier without changing it."""

    def part(kind: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(kind + data)
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)

    rows = b"".join(
        b"\0" + bytes((seed + x + y) % 256 for x in range(width * 3)) for y in range(height)
    )
    return (
        b"\x89PNG\r\n\x1a\n"
        + part(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + part(b"tEXt", b"Comment\0" + b"x" * pad)
        + part(b"IDAT", zlib.compress(rows))
        + part(b"IEND", b"")
    )


def mp4(size: int = 2000) -> bytes:
    """What an MP4 starts with; not one a player can play."""
    return b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom" + bytes(
        i % 251 for i in range(size - 24)
    )
