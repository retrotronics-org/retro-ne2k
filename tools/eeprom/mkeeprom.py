#!/usr/bin/env python3
"""mkeeprom - build / decode the 93C46 EEPROM image for the AX88796B.

The AX88796B auto-loads a 93C46 (64 x 16-bit words, 128 bytes) at power-up,
hard reset, or when the host sets REER (CR page 3, offset 0Ch).  Layout
(AX88796B datasheet section 3.1 "EEPROM Memory Mapping"):

  word 0   5AA5h       signature; anything else and the chip ignores the EEPROM
  word 1   0006h       number of words the loader reads (normally 6)
  word 2   config      bits 10:8 PHY mode, bit5 IRQ push-pull, bit4 IRQ
                       active-high, bit2 NE2000 PROM signature 'W' (57h)
  word 3-5 MAC         low byte first: word3 = MAC[1]<<8 | MAC[0]
  word 6.. free        not used by the chip (user data)

Usage:
  mkeeprom.py build  definition.json -o eeprom.bin [--mac xx:..] [--byte-order le|be]
  mkeeprom.py decode eeprom.bin [--byte-order le|be]
  mkeeprom.py example > eeprom.json

Every field in the JSON may be either a plain value or an object of the form
{"value": <v>, "doc": "<text>"}; the "doc" text is ignored.  Keys beginning
with "_" are comments and are ignored.  See example.json for every field.
"""

import argparse
import json
import re
import sys

WORDS = 64
SIGNATURE = 0x5AA5

PHY_MODES = {
    "auto": 0,          # auto-negotiate, advertise everything
    "auto-100": 1,      # auto-negotiate, advertise 100 FDX/HDX only
    "auto-10": 2,       # auto-negotiate, advertise 10 FDX/HDX only
    "100-fdx": 4,       # forced 100 Mb/s full duplex
    "100-hdx": 5,       # forced 100 Mb/s half duplex
    "10-fdx": 6,        # forced 10 Mb/s full duplex
    "10-hdx": 7,        # forced 10 Mb/s half duplex
}
PHY_NAMES = {v: k for k, v in PHY_MODES.items()}
PHY_NAMES[3] = "reserved"

EXAMPLE = {
    "_comment": [
        "AX88796B 93C46 EEPROM definition for the Tandy PLUS Ethernet card.",
        "Build with:  python3 mkeeprom.py build example.json -o eeprom.bin",
        "Every field is {\"value\": ..., \"doc\": ...}; a bare value also works.",
        "Numbers may be JSON integers or strings such as \"0x5AA5\"."
    ],
    "byte_order": {
        "value": "le",
        "doc": "Byte order of each 16-bit word in the output file. 'le' "
               "(low byte first, file starts A5 5A) is what EEPROG reads "
               "and writes and matches the original card dump. Use 'be' "
               "if your external programmer shows word 0 as 5A A5."
    },
    "size": {
        "value": 128,
        "doc": "Image size in bytes. 128 for a 93C46 (64 x 16). Must be "
               "even and 12..128."
    },
    "fill": {
        "value": "0xFFFF",
        "doc": "Value written to every unused word (6..63). FFFFh is the "
               "erased state of a 93C46."
    },
    "signature": {
        "value": "0x5AA5",
        "doc": "Word 0. Must be 5AA5h or the AX88796B ignores the EEPROM "
               "and comes up with MAC 00:00:00:00:00:00 and default "
               "configuration."
    },
    "word_count": {
        "value": 6,
        "doc": "Word 1. Number of words the AX88796B loader reads, "
               "including words 0 and 1. The datasheet uses 6 "
               "(signature, count, config, 3 x MAC)."
    },
    "phy_mode": {
        "value": "auto",
        "doc": "Word 2 bits 10:8. One of: auto (all capabilities), "
               "auto-100, auto-10, 100-fdx, 100-hdx, 10-fdx, 10-hdx."
    },
    "irq_push_pull": {
        "value": True,
        "doc": "Word 2 bit 5 (IRQ_TYPE_EEP). true = IRQ pin push-pull, "
               "false = open-drain. The PLUS bus/8259 needs push-pull "
               "(there is no pull-up on the card). AXPKT also forces this "
               "via BTCR, but setting it here makes the card usable by "
               "drivers that do not know about BTCR."
    },
    "irq_active_high": {
        "value": True,
        "doc": "Word 2 bit 4 (IRQ_POL_EEP). true = IRQ active high, as an "
               "edge-triggered ISA 8259 requires. false = active low (chip "
               "default) which ISA hosts never see."
    },
    "ne2000_prom_w": {
        "value": True,
        "doc": "Word 2 bit 2 (NE2000_PROM). true = PROM bytes 1Ch-1Fh read "
               "'W' (57h) = word-mode NE2000 signature; false = 'B' (42h) "
               "= byte-mode NE1000 signature. Several NE2000 drivers only "
               "accept 'W'."
    },
    "mac": {
        "value": "02:00:4E:45:32:01",
        "doc": "Words 3-5. Station address, xx:xx:xx:xx:xx:xx. Must not "
               "be multicast (bit 0 of first octet) or all-zero. Use a "
               "locally administered address (first octet bit 1 set, e.g. "
               "02:...) unless you own an OUI. Can be overridden with "
               "--mac on the command line."
    },
    "user_words": {
        "value": {},
        "doc": "Optional raw words beyond the loader area, as "
               "{\"<word index 6..63>\": \"0x1234\"}. Ignored by the chip; "
               "handy for a board serial or revision tag, e.g. "
               "{\"62\": \"0x0003\", \"63\": \"0x0001\"}."
    }
}


def val(d, key, default=None):
    v = d.get(key, default)
    if isinstance(v, dict) and "value" in v:
        v = v["value"]
    return v


def num(v, name, lo=0, hi=0xFFFF):
    if isinstance(v, bool):
        raise ValueError(f"{name}: expected a number")
    if isinstance(v, str):
        v = int(v, 0)
    if not isinstance(v, int) or not lo <= v <= hi:
        raise ValueError(f"{name}: {v!r} not in {lo:#x}..{hi:#x}")
    return v


def flag(v, name):
    if not isinstance(v, bool):
        raise ValueError(f"{name}: expected true/false")
    return v


def parse_mac(s):
    if not isinstance(s, str) or not re.fullmatch(r"([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}", s):
        raise ValueError(f"mac: {s!r} is not xx:xx:xx:xx:xx:xx")
    mac = bytes(int(x, 16) for x in re.split(r"[:-]", s))
    if mac[0] & 1:
        raise ValueError("mac: multicast bit set in first octet")
    if not any(mac):
        raise ValueError("mac: all-zero address")
    return mac


def build(d, mac_override=None, order_override=None):
    order = order_override or val(d, "byte_order", "le")
    if order not in ("le", "be"):
        raise ValueError("byte_order must be 'le' or 'be'")
    size = num(val(d, "size", 128), "size", 12, WORDS * 2)
    if size & 1:
        raise ValueError("size must be even")
    fill = num(val(d, "fill", 0xFFFF), "fill")

    words = [fill] * (size // 2)
    words[0] = num(val(d, "signature", SIGNATURE), "signature")
    words[1] = num(val(d, "word_count", 6), "word_count", 0, size // 2)

    phy = val(d, "phy_mode", "auto")
    if phy not in PHY_MODES:
        raise ValueError(f"phy_mode: {phy!r} not one of {', '.join(PHY_MODES)}")
    cfg = PHY_MODES[phy] << 8
    if flag(val(d, "irq_push_pull", True), "irq_push_pull"):
        cfg |= 0x20
    if flag(val(d, "irq_active_high", True), "irq_active_high"):
        cfg |= 0x10
    if flag(val(d, "ne2000_prom_w", True), "ne2000_prom_w"):
        cfg |= 0x04
    words[2] = cfg

    mac = parse_mac(mac_override or val(d, "mac"))
    for i in range(3):
        words[3 + i] = mac[2 * i] | mac[2 * i + 1] << 8

    for k, v in (val(d, "user_words", {}) or {}).items():
        i = num(int(k, 0) if isinstance(k, str) else k, "user_words index", 6, size // 2 - 1)
        words[i] = num(v, f"user_words[{k}]")

    if words[0] != SIGNATURE:
        print("warning: signature is not 5AA5h, the chip will ignore this EEPROM", file=sys.stderr)
    if words[1] < 6:
        print("warning: word_count < 6, the MAC will not be (fully) loaded", file=sys.stderr)
    if not mac[0] & 2:
        print("warning: MAC is universally administered; make sure you own that OUI", file=sys.stderr)
    if mac == bytes.fromhex("AABBCCDDEEFF"):
        print("warning: placeholder MAC AA:BB:CC:DD:EE:FF", file=sys.stderr)

    out = bytearray()
    for w in words:
        out += w.to_bytes(2, "little" if order == "le" else "big")
    return bytes(out)


def decode(data, order="le"):
    if not 12 <= len(data) <= WORDS * 2 or len(data) & 1:
        raise ValueError("image must be an even number of bytes, 12..128")
    bo = "little" if order == "le" else "big"
    w = [int.from_bytes(data[i:i + 2], bo) for i in range(0, len(data), 2)]
    if w[0] != SIGNATURE and int.from_bytes(data[0:2], "big" if bo == "little" else "little") == SIGNATURE:
        print(f"note: signature matches with the other byte order; try --byte-order "
              f"{'be' if order == 'le' else 'le'}")
    mac = bytes(b for i in (3, 4, 5) for b in (w[i] & 0xFF, w[i] >> 8))
    c = w[2]
    print(f"word0 signature   {w[0]:04X}h {'ok' if w[0] == SIGNATURE else 'BAD (chip ignores EEPROM)'}")
    print(f"word1 word count  {w[1]}")
    print(f"word2 config      {c:04X}h")
    print(f"  phy_mode        {PHY_NAMES[(c >> 8) & 7]}")
    print(f"  irq_push_pull   {bool(c & 0x20)}")
    print(f"  irq_active_high {bool(c & 0x10)}")
    print(f"  ne2000_prom_w   {bool(c & 0x04)} ('{'W' if c & 4 else 'B'}')")
    if c & 0xF8CB:
        print(f"  reserved bits set: {c & 0xF8CB:04X}h")
    print(f"word3-5 mac       {':'.join(f'{b:02X}' for b in mac)}")
    extra = {i: x for i, x in enumerate(w) if i >= 6 and x != 0xFFFF}
    for i, x in extra.items():
        print(f"word{i:<2} user       {x:04X}h")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="JSON definition -> binary image")
    b.add_argument("json")
    b.add_argument("-o", "--output", required=True)
    b.add_argument("--mac", help="override the MAC from the JSON")
    b.add_argument("--byte-order", choices=("le", "be"))
    d = sub.add_parser("decode", help="print the fields of a binary image")
    d.add_argument("bin")
    d.add_argument("--byte-order", choices=("le", "be"), default="le")
    sub.add_parser("example", help="print a fully documented example JSON")
    a = ap.parse_args()

    try:
        if a.cmd == "build":
            with open(a.json) as f:
                img = build(json.load(f), a.mac, a.byte_order)
            with open(a.output, "wb") as f:
                f.write(img)
            print(f"{a.output}: {len(img)} bytes")
        elif a.cmd == "decode":
            with open(a.bin, "rb") as f:
                decode(f.read(), a.byte_order)
        else:
            json.dump(EXAMPLE, sys.stdout, indent=2)
            print()
    except (ValueError, OSError, json.JSONDecodeError) as e:
        sys.exit(f"mkeeprom: {e}")


if __name__ == "__main__":
    main()
