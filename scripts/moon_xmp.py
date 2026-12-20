"""A Moon picture's coordinates, carried in the JPEG itself as XMP.

The names and meanings are those of the JSON record: see
docs/moon-coordinates.md in lunar-observer, the contract both repos keep.
Only the fields listed here are written, so nothing else in a record can
reach a picture by accident. The pixels aren't touched.

A mosaic's JPEG also says how it was captured: a second group in the same
packet (CAPTURE), apart from the coordinates, and the EXIF tags that fit."""

from __future__ import annotations

import re
import struct
from pathlib import Path
from xml.sax.saxutils import quoteattr, unescape

NS = "https://harmonic-systems-home.github.io/lunar-observer/ns/moon/1/"
CAPTURE_NS = "https://harmonic-systems-home.github.io/lunar-observer/ns/capture/1/"
# Numbers are given as one value, or "low-high" where tiles differ.
CAPTURE = ("camera", "telescope", "aperture_mm", "focal_length_mm", "exposure_ms", "gain", "tiles", "frames_recorded",
           "frames_saved", "frames_stacked", "stacker", "stitcher")
HEAD = b"http://ns.adobe.com/xap/1.0/\0"
NUMBERS = ("cx", "cy", "r", "north_deg", "sub_earth_lat", "sub_earth_lon", "distance_radii", "sub_solar_lat", "sub_solar_lon",
           "zenith_up_north_deg")
INTEGERS = ("format", "width", "height")
TEXTS = ("utc", "method", "note")


def said(v) -> str:
    """A value, or a [low, high] pair, in words."""
    if isinstance(v, (list, tuple)):
        return f"{v[0]:g}" if v[0] == v[1] else f"{v[0]:g}-{v[1]:g}"
    return f"{v:g}" if isinstance(v, (int, float)) else str(v)


def moon_group(record: dict) -> str:
    values = {k: str(record[k]) for k in INTEGERS + NUMBERS + TEXTS if record.get(k) is not None}
    values["mirrored"] = "True" if record.get("mirrored") else "False"
    attrs = "\n".join(f"   moon:{k}={quoteattr(v)}" for k, v in values.items())
    return f'  <rdf:Description rdf:about="" xmlns:moon={quoteattr(NS)}\n{attrs}/>\n'


def capture_group(values: dict) -> str:
    attrs = "\n".join(f"   capture:{k}={quoteattr(said(values[k]))}" for k in CAPTURE if values.get(k) is not None)
    return f'  <rdf:Description rdf:about="" xmlns:capture={quoteattr(CAPTURE_NS)}\n{attrs}/>\n'


def packet(record: dict | None, capture: dict | None = None) -> bytes:
    groups = (moon_group(record) if record else "") + (capture_group(capture) if capture else "")
    return (f'<?xpacket begin="\ufeff" id="W5M0MpCehiHzreSzNTczkc9d"?>\n<x:xmpmeta xmlns:x="adobe:ns:meta/">\n'
            f' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\n'
            f'{groups}'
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


def ours(xmp: bytes) -> bool:
    """Whether a packet holds only groups written here."""
    groups = [n for n in (NS, CAPTURE_NS) if f'="{n}"'.encode() in xmp]
    return bool(groups) and xmp.count(b"<rdf:Description") == len(groups) and xmp.count(b"xmlns:") == 2 + len(groups)


def embed(jpeg: Path, record: dict | None = None, capture: dict | None = None) -> bool:
    """Puts the record, the capture's details or both in the JPEG, in place of
    any XMP packet of ours there; a group not given stays as it was. False if
    it already held just this. Another program's XMP isn't overwritten:
    ValueError."""
    b = jpeg.read_bytes()
    new = HEAD + packet(record or read(jpeg), capture or read_capture(jpeg))
    seg = b"\xff\xe1" + struct.pack(">H", len(new) + 2) + new
    at = 2
    for marker, s, e in list(_segments(b)):
        if marker == 0xE0:
            at = e
        elif marker == 0xE1 and b[s + 4:s + 4 + len(HEAD)] == HEAD:
            if b[s:e] == seg:
                return False
            if not ours(b[s:e]):
                raise ValueError(f"{jpeg.name}: holds another program's XMP")
            b = b[:s] + b[e:]
            at = min(at, s) if at > s else at
    tmp = jpeg.with_name(jpeg.name + ".part")
    tmp.write_bytes(b[:at] + seg + b[at:])
    tmp.replace(jpeg)
    return True


def _attributes(jpeg: Path, prefix: str, ns: str) -> dict[str, str] | None:
    b = jpeg.read_bytes()
    for marker, s, e in _segments(b):
        if marker == 0xE1 and b[s + 4:s + 4 + len(HEAD)] == HEAD and f'="{ns}"'.encode() in b[s:e]:
            t = b[s + 4 + len(HEAD):e].decode()
            return {k: unescape(x, {"&quot;": '"', "&#10;": "\n"}) for k, x in re.findall(rf'\b{prefix}:(\w+)="([^"]*)"', t)
                    if x != ns}
    return None


def read(jpeg: Path) -> dict | None:
    """The record in a JPEG that embed() wrote, or None."""
    v = _attributes(jpeg, "moon", NS)
    return v and {k: int(x) if k in INTEGERS else float(x) if k in NUMBERS else x == "True" if k == "mirrored" else x
                  for k, x in v.items()}


def read_capture(jpeg: Path) -> dict[str, str] | None:
    """The capture's details in a JPEG that embed() wrote, as text, or None."""
    return _attributes(jpeg, "capture", CAPTURE_NS)


def embed_exif(jpeg: Path, capture: dict) -> bool:
    """The EXIF tags that fit: the camera's name, the exposure (if every tile
    had the same) and the telescope's own focal length. False if it already
    held just this; a picture with another program's EXIF is left alone."""
    from PIL import Image
    from PIL.TiffImagePlugin import IFDRational

    x = Image.Exif()
    if capture.get("camera"):
        x[0x0110] = capture["camera"]
    x[0x0131] = "Moon Mosaic"
    sub = x.get_ifd(0x8769)
    ms = capture.get("exposure_ms")
    if ms and ms[0] == ms[1]:
        sub[0x829A] = IFDRational(round(ms[0] * 1000), 1_000_000)
    if capture.get("focal_length_mm"):
        sub[0x920A] = IFDRational(round(capture["focal_length_mm"]), 1)
    body = x.tobytes()
    body = body if body.startswith(b"Exif\0\0") else b"Exif\0\0" + body
    seg = b"\xff\xe1" + struct.pack(">H", len(body) + 2) + body
    b = jpeg.read_bytes()
    at = 2
    for marker, s, e in list(_segments(b)):
        if marker == 0xE0:
            at = e
        elif marker == 0xE1 and b[s + 4:s + 10] == b"Exif\0\0":
            if b[s:e] == seg or b"Moon Mosaic\0" not in b[s:e]:
                return False
            b = b[:s] + b[e:]
            break
    tmp = jpeg.with_name(jpeg.name + ".part")
    tmp.write_bytes(b[:at] + seg + b[at:])
    tmp.replace(jpeg)
    return True
