# Retro NE2K

NE2000-compatible Ethernet adapters for vintage personal computers, based on
the ASIX AX88796B Fast Ethernet controller.

Retro NE2K is a Retrotronics hardware project with the goal of bringing
twisted-pair Ethernet connectivity to vintage PC-class systems using
modern, compact Ethernet controller hardware and a compatible packet driver.

## Hardware

| Target platform | Status |
| --- | --- |
| [Tandy 1000 Plus](hardware/tandy-plus/) | Existing P2 board design, imported from SVN |
| PC-compatible ISA | Planned |
| IBM PCjr | Planned |

The Tandy Plus card is the only existing hardware design at present. The
other target platforms are planned, not available designs.

## Controller

The [ASIX AX88796B](https://www.asix.com.tw/en/product/EmbeddedEthernet/1-PortEthernet/AX88796B)
combines a 10/100 Mb/s MAC and PHY with 16 KiB of on-chip packet buffer SRAM
and an NE2000-compatible register interface. It supports both 8-bit and
16-bit host interfaces; the existing Plus adapter uses the 8-bit interface.

The objective is to reuse as much of the controller design and driver code as
practical across the three host platforms. Actual throughput will depend on
the host interface, processor and software; the PHY link rate is not a
guarantee of throughput on a vintage machine.

## Software

- [driver/](driver/): **AXPKT**, a DOS packet driver (PD spec 1.09, class
  1, basic + extended) for the AX88796B in 8-bit mode. It uses only 8086
  instructions and sets the IRQ pin push-pull and active high (BTCR).
  Unmodified NE2000 drivers do not work on this card: they leave the IRQ
  open-drain and active low, and most use word-mode I/O.
- [tools/eeprom/](tools/eeprom/): `mkeeprom.py` builds or decodes the 93C46
  image from a documented JSON definition. `EEPROG.EXE` reads and programs
  the EEPROM in-circuit from DOS.

AXPKT has been tested under QEMU (FreeDOS, mTCP) in generic NE2000 mode
only. Real-hardware testing is outstanding; see the
[Tandy Plus TODO list](hardware/tandy-plus/README.md#todo).

Remaining work:

- Testing on the Tandy Plus card, after the decoder and oscillator fixes.
- Adapting and testing on ISA and PCjr hardware as those versions become
  available.

## Repository layout

```text
hardware/
  tandy-plus/    Plus card schematic, PCB, PDF, backplate and 16V8 decoder.pld
driver/          AXPKT packet driver (WASM source, prebuilt axpkt.com)
tools/eeprom/    EEPROM image builder (Python) and DOS programmer (C)
docs/            ASIX AX88796B datasheet, product brief, reference schematics
Makefile         Top-level GNU Make build (Open Watcom toolchain)
```

Future host-specific hardware will have separate directories under
`hardware/`.

## Building

Everything is built with [Open Watcom 2.0](https://github.com/open-watcom/open-watcom-v2)
(`wasm`, `wcc`, `wlink`) driven by GNU Make:

```
make                     # driver/axpkt.com and tools/eeprom/eeprog.exe
make clean
make WATCOM=/path/to/ow  # if Open Watcom is not in /opt/owc2
```

## Project status

This repository preserves the current design files from
[the legacy Retrotronics SVN project](https://retrotronics.org/svn/plus_ethernet/)
(repository revision 168). It is not a verified manufacturing release or a
claim of tested compatibility with any operating system or networking stack.

See the [Tandy Plus board notes](hardware/tandy-plus/README.md) for the switch
settings, design details and outstanding bring-up work.

## References

- [AX88796B product page and documentation](https://www.asix.com.tw/en/product/EmbeddedEthernet/1-PortEthernet/AX88796B)
  (local copies in [docs/](docs/))
- [Retrotronics](https://retrotronics.org/)

Original hardware design: Alan Hightower / Retrotronics.
