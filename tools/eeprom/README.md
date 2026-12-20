# EEPROM tools

The AX88796B loads its MAC address and configuration from a 93C46 serial
EEPROM (64 x 16-bit words) at power-up, hard reset, or when the host sets
REER. Two tools are provided:

| Tool | Runs on | Purpose |
| --- | --- | --- |
| `mkeeprom.py` | any host with Python 3 | Build a 128-byte image from a JSON definition, or decode an image |
| `eeprog.exe` | DOS on the target machine (8088+) | Read, program and verify the EEPROM in-circuit through the AX88796B |

## Image layout

| Word | Value | Meaning |
| --- | --- | --- |
| 0 | `5AA5h` | Signature; any other value and the chip ignores the EEPROM |
| 1 | `0006h` | Words read by the chip's loader |
| 2 | `0034h` recommended | bits 10:8 PHY mode, bit 5 IRQ push-pull, bit 4 IRQ active high, bit 2 NE2000 PROM signature `W` |
| 3-5 | MAC | low byte first: word 3 = `MAC[1]<<8 \| MAC[0]` |
| 6-63 | `FFFFh` | unused by the chip; free for user data |

Image files store each word low byte first, so a valid file starts with
`A5 5A 06 00 34 00`. The original card dump had word 2 = `0000h`. That
means an open-drain, active-low IRQ, which the Tandy/ISA 8259 never sees,
and the `B` PROM signature. Its MAC was the placeholder `AA:BB:CC:DD:EE:FF`.

## mkeeprom.py

```
python3 mkeeprom.py example > my.json        # fully documented template
python3 mkeeprom.py build my.json -o my.bin [--mac 02:00:4E:45:32:07] [--byte-order be]
python3 mkeeprom.py decode my.bin [--byte-order be]
```

[example.json](example.json) documents every field. Each field is either a
bare value or `{"value": ..., "doc": "..."}`. Keys starting with `_` are
comments. `--mac` makes it easy to give each board its own address. Use
`--byte-order be` for an external programmer that shows word 0 as `5A A5`.
[example.bin](example.bin) is the image built from `example.json`.

## EEPROG (DOS)

```
EEPROG [-p io] [-f] [info | read FILE | write FILE | mac MAC | config HEX | reload]
```

* `info` (default) decodes the EEPROM and shows the MAC the chip loaded.
* `read FILE` saves a 128-byte image.
* `write FILE` programs only the words that differ, verifies all 64, then
  reloads the chip.
* `mac 02:00:4E:45:32:07` and `config 0034` change one field in place.
* `-p` sets the I/O base in hex (default 300). `-f` skips the safety checks.

Typical first-time fix for a card with the original EEPROM contents:

```
EEPROG read ORIG.BIN
EEPROG config 0034
EEPROG mac 02:00:4E:45:32:01
```

Then power-cycle the machine so every setting takes effect.

How it works: EEPROG resets the chip and checks that it is an AX88796B. It
requires DSR bit 3 = 0 and D_RDY, and the internal PHY (MII address 10h,
read through MEMR MDC/MDIO) must return ID1 = 003Bh. It then bit-bangs the 93C46 through MEMR (offset
14h): bit 7 EECK, bit 6 EEO, bit 5 EEI, bit 4 EECS, bit 1 DIR. On this card
the EEPROM DI and DO pins are both tied to EEDIO, so EEPROG switches DIR to
input with the I/O write right after the last address clock of a READ.
That keeps the brief turnaround overlap to about one bus cycle; the ASIX
connection diagram has the same direct tie. EECS and EECK are power-up strap pins
(low = ISA mode), so they are always left low on exit. EEPROG refuses to run
while any packet driver is loaded (`AXPKT -u` first). Interrupts are masked
only while a single word is being transferred.

The U2 ORG pin is not connected in the schematic. That gives x16 organisation
on Microchip/Atmel 93C46 parts, which is what the AX88796B requires. Do not
fit a 93C46 that defaults to x8 with ORG open.

## Build

```
make                # eeprog.exe (wcc -bt=dos -0 -ms); WATCOM defaults to /opt/owc2
make example        # regenerate example.json / example.bin
```

## Testing status

`mkeeprom.py` reproduces the corrected image byte for byte. EEPROG was built
and run under QEMU (`ne2k_isa`, FreeDOS). QEMU has no AX88796B registers or
EEPROM, so only the argument handling, the packet-driver check and the
non-AX refusal, file-size and config validation were exercised. The 93C46 bit-bang path has **not** been
tested on real hardware yet.
