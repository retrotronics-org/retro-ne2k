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

## Software roadmap

A working DOS packet driver is planned. No packet-driver source or executable
is included yet. Register-level NE2000 compatibility is a starting point, not
a claim that an unmodified conventional NE2000 driver works on this card.

Initial driver work will focus on:

- Detecting and initializing the controller in 8-bit host mode.
- Configuring the MAC address and receive/transmit buffer rings.
- Implementing packet transmission, reception and interrupt handling.
- Implementing the DOS packet-driver API for compatible TCP/IP applications.
- Validating on the Tandy Plus card, then adapting and testing on ISA and PCjr
  hardware as those versions become available.

## Repository layout

```text
hardware/
  tandy-plus/    Existing Plus card schematic, PCB, PDF and backplate
```

Future host-specific hardware will have separate directories under
`hardware/`; driver source will have its own directory when available.

## Project status

This repository preserves the current design files from
[the legacy Retrotronics SVN project](https://retrotronics.org/svn/plus_ethernet/)
(repository revision 168). It is not a verified manufacturing release or a
claim of tested compatibility with any operating system or networking stack.

See the [Tandy Plus board notes](hardware/tandy-plus/README.md) for the switch
settings, design details and outstanding bring-up work.

## References

- [AX88796B product page and documentation](https://www.asix.com.tw/en/product/EmbeddedEthernet/1-PortEthernet/AX88796B)
- [Retrotronics](https://retrotronics.org/)

Original hardware design: Alan Hightower / Retrotronics.
