# Tandy 1000 Plus Ethernet adapter — Rev. P2

An NE2000-style 8-bit Ethernet adapter for the Tandy 1000 Plus expansion
interface. The schematic and PCB are marked P2 and use the ASIX AX88796B
Ethernet controller.

## Design files

| File | Description |
| --- | --- |
| [plus_ethernet.sch](plus_ethernet.sch) | EAGLE 7.7.0 schematic, one sheet |
| [plus_ethernet.brd](plus_ethernet.brd) | Matching EAGLE 7.7.0 two-layer PCB |
| [plus_ethernet.pdf](plus_ethernet.pdf) | Schematic in PDF format |
| [tandy_plus_backplatev2.fpd](tandy_plus_backplatev2.fpd) | Rear backplate mechanical design (Front Panel Designer format) |

Keep the EAGLE board and schematic together with their shared base filename.
The component definitions are embedded in the design files.

## Hardware overview

| Function | Implementation shown in schematic |
| --- | --- |
| Host connection | Tandy Plus expansion connector; SD0–SD7, SA0–SA9, I/O strobes, AEN, reset and selectable IRQ |
| Ethernet controller | U1 — ASIX AX88796B, integrated MAC/PHY for 10BASE-T and 100BASE-TX and packet RAM |
| Address decode and reset | U$2 — 16V8 programmable logic, generates active-low chip select and reset |
| Configuration storage | U2 — 93C46 serial EEPROM, as marked in the schematic |
| Clock | XO1 — 25 MHz oscillator |
| Network connector | J1 — RB1-125BAG1A RJ45 with magnetics |
| Power | +5 V from host, local 3.3 V LDO, controller-derived 1.8 V rail |
| Status | Link/activity and speed indications; separate full-duplex/collision LED signal |
| Configuration | Six-position DIP switch SW1 for IRQ routing and I/O base address |

## DIP-switch configuration

The following tables are transcribed from the P2 PCB silkscreen. These
settings describe the design intent and should be checked against the
programmed 16V8 logic and actual hardware before use.

### Interrupt routing

Select exactly one interrupt line. Do not enable multiple IRQ switches
simultaneously.

| IRQ | SW1 | SW2 | SW3 |
| --- | --- | --- | --- |
| IRQ2 | ON | OFF | OFF |
| IRQ3 | OFF | ON | OFF |
| IRQ4 | OFF | OFF | ON |

### I/O base address

| Base (hex) | SW4 | SW5 | SW6 |
| --- | --- | --- | --- |
| 200h | OFF | OFF | OFF |
| 240h | OFF | OFF | ON |
| 280h | OFF | ON | OFF |
| 2C0h | OFF | ON | ON |
| 300h | ON | OFF | OFF |
| 340h | ON | OFF | ON |
| 380h | ON | ON | OFF |
| 3C0h | ON | ON | ON |

Choose an address and interrupt that do not conflict with installed hardware.
Here SW1–SW6 refer to the six individual positions of the schematic component
SW1.

## Before fabrication and bring-up

- Review the schematic and board in a compatible EAGLE installation and run
  ERC and DRC. The layout has no explicit layer-19 unrouted wire segments in
  the imported XML, but this is not a substitute for a full connectivity and
  manufacturing review.
- Confirm the exact 16V8 device and obtain or reconstruct its logic
  equations and programming image. Neither is included in this snapshot.
- Confirm EEPROM type, organization and provisioning requirements, including
  the MAC address.
- Select and verify the regulator part number (U3 is identified generically
  in the CAD file), component ratings, connector footprint and backplate fit.
- Export and inspect fabrication files and a validated BOM before ordering.
- Validate controller reset, I/O decoding, IRQ behavior, link negotiation and
  frame transmission/reception.
- Test the planned packet driver on real Tandy hardware.

No production Gerber set, verified BOM, PLD programming image, EEPROM image or
packet-driver executable is present in the legacy SVN snapshot. Assembly and
functional test status have not been established from the source files alone.
