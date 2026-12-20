"""A Moon picture's coordinates, carried in the JPEG itself as XMP.

The names and meanings are those of the JSON record: see
docs/moon-coordinates.md in lunar-observer, the contract both repos keep.
Only the fields listed here are written, so nothing else in a record can
reach a picture by accident. The pixels aren't touched."""

from __future__ import annotations

import re
import struct
from pathlib import Path
from xml.sax.saxutils import quoteattr, unescape

NS = "https://harmonic-systems-home.github.io/lunar-observer/ns/moon/1/"
HEAD = b"http://ns.adobe.com/xap/1.0/\0"
NUMBERS = ("cx", "cy", "r", "north_deg", "sub_earth_lat", "sub_earth_lon", "distance_radii", "sub_solar_lat", "sub_solar_lon",
           "zenith_up_north_deg")
INTEGERS = ("format", "width", "height")
TEXTS = ("utc", "method", "note")


def packet(record: dict) -> bytes:
    values = {k: str(record[k]) for k in INTEGERS + NUMBERS + TEXTS if record.get(k) is not None}
    values["mirrored"] = "True" if record.get("mirrored") else "False"
    attrs = "\n".join(f"   moon:{k}={quoteattr(v)}" for k, v in values.items())
    return (f'<?xpacket begin="\ufeff" id="W5M0MpCehiHzreSzNTczkc9d"?>\n<x:xmpmeta xmlns:x="adobe:ns:meta/">\n'
            f' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\n'
            f'  <rdf:Description rdf:about="" xmlns:moon={quoteattr(NS)}\n{attrs}/>\n'
            f' </rdf:RDF>\n</x:xmpmeta>\n<?xpacket end="w"?>').encode()


def _segments(b: bytes):
    """(marker, start, end) of the segments before the picture's data."""
    if b[:2] != b"\xff\xd8":
        raise ValueError("not a JPEG")
    at = 2
    while b[at] == 0xFF and b[at + 1] != 0xDA:
        n = struct.unpack(">H", b[at + 2:at + 4])[0]
        yield b[at + 1], at, at + 2 + n
        at += 2 + n


def embed(jpeg: Path, record: dict) -> bool:
    """Puts the record in the JPEG, in place of any XMP packet of ours there.
    False if it already held just this. Another program's XMP isn't
    overwritten: ValueError."""
    b = jpeg.read_bytes()
    new = HEAD + packet(record)
    seg = b"\xff\xe1" + struct.pack(">H", len(new) + 2) + new
    at = 2
    for marker, s, e in list(_segments(b)):
        if marker == 0xE0:
            at = e
        elif marker == 0xE1 and b[s + 4:s + 4 + len(HEAD)] == HEAD:
            if b[s:e] == seg:
                return False
            if NS.encode() not in b[s:e] or b[s:e].count(b"<rdf:Description") != 1 or b[s:e].count(b"xmlns:") != 3:
                raise ValueError(f"{jpeg.name}: holds another program's XMP")
            b = b[:s] + b[e:]
            at = min(at, s) if at > s else at
    tmp = jpeg.with_name(jpeg.name + ".part")
    tmp.write_bytes(b[:at] + seg + b[at:])
    tmp.replace(jpeg)
    return True


def read(jpeg: Path) -> dict | None:
    """The record in a JPEG that embed() wrote, or None."""
    b = jpeg.read_bytes()
    for marker, s, e in _segments(b):
        if marker == 0xE1 and b[s + 4:s + 4 + len(HEAD)] == HEAD and NS.encode() in b[s:e]:
            t = b[s + 4 + len(HEAD):e].decode()
            v = {k: unescape(x, {"&quot;": '"', "&#10;": "\n"}) for k, x in re.findall(r'moon:(\w+)="([^"]*)"', t)}
            return {k: int(x) if k in INTEGERS else float(x) if k in NUMBERS else x == "True" if k == "mirrored" else x
                    for k, x in v.items()}
    return None
