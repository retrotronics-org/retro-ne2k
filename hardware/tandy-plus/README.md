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
| [decoder.pld](decoder.pld) | CUPL source for the U$2 16V8 address decoder (Revision 02, corrected) |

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

The following tables are transcribed from the P2 PCB silkscreen. The I/O
base table matches the Revision 02 [decoder.pld](decoder.pld). A 16V8
programmed with the original Revision 01 equations decodes 100h-1C0h
instead of 200h-2C0h when SW4 is OFF (see Known issues).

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

## Address decoder (16V8)

U$2 decodes SA6-SA9 against the SEL0-SEL2 switches (SW1 positions 4-6, 10K
pull-ups to +5 V, ON = 0) and inverts the ISA RESET for the AX88796B:

```
CS     = SA9 & (SEL0 $ SA8) & (SEL1 $ SA7) & (SEL2 $ SA6);
RESETO = !RESETI;
```

SA0-SA5 go directly to the AX88796B. SA5 high selects the data port, so the
card occupies 64 ports: base+20h-3Fh alias the data port. Leave that range
free as well.

## EEPROM

U2 is a 93C46 (64 x 16). Its contents set the MAC, the PHY mode and the IRQ
pin type and polarity. The P2 board needs word 2 = `0034h`, which gives a
push-pull, active-high IRQ and the `W` NE2000 PROM signature. Build images
with [tools/eeprom/mkeeprom.py](../../tools/eeprom/), and read or program the
EEPROM in-circuit with `EEPROG`. U2 ORG is not connected, which selects x16
on Microchip/Atmel parts.

## Known issues (Rev. P2)

1. **Decoder equations (fixed in decoder.pld Revision 02).** Revision 01
   used `CS = (SEL0 $ SA9) & SA8 & ...`, which swapped SA9 and SA8. Bases
   300h-3C0h (SW4 ON) worked, but SW4 OFF decoded 100h-1C0h, which matches
   none of the silkscreen settings. Any
   16V8 programmed from the old source must be reprogrammed.
2. **Oscillator voltage.** XO1 (25 MHz ASDMB) is powered from +3V3 and drives
   XTALIN (pin 61) through R3. The AX88796B XTALIN is a 1.8 V input; the
   datasheet and the ASIX reference schematic say it does not tolerate 3.3 V.
   Use a 1.8 V oscillator, or a 25 MHz crystal and load capacitors as in the
   ASIX reference design.
3. **IRQ polarity.** At power-up, with EEPROM word 2 = `0000h`, the IRQ pin
   is open-drain and active low. The Tandy/ISA 8259 needs an active-high
   edge, and there is no pull-up. Either program EEPROM word 2 = `0034h` or
   use a driver that writes BTCR = 30h. [AXPKT](../../driver/) writes
   BTCR and warns when word 2 is still `0000h`. This is why stock NE2000 packet drivers never received
   interrupts.
4. **8-bit data path.** Only SD0-SD7 are connected and IOIS16 is unused.
   Drivers must clear DCR.WTS and use byte I/O. Most NE2000 drivers assume
   word mode.

## TODO

- [ ] **Reprogram the 16V8** with [decoder.pld](decoder.pld) Revision 02
      (compile with WinCUPL or another CUPL-compatible tool for
      `g16v8a`), then check that every SW4-SW6 setting decodes at the
      silkscreen address.
- [ ] **Dead-bug a 1.8 V oscillator** on the P2 board. Remove XO1 and fit
      a 1.8 V-rated 25 MHz CMOS oscillator, powered from a small 1.8 V LDO
      off +3V3. The AX88796B 1.8 V rail is only acceptable if its load
      budget allows. Drive XTALIN through R3 and check the XTALIN swing and
      frequency with a scope.
- [ ] **Program the EEPROM** to word 2 = `0034h` and a unique MAC (`EEPROG
      config 0034`, `EEPROG mac ...`).
- [ ] **Test on real hardware** (Tandy 1000 EX/HX):
  - [ ] `EEPROG info`, `read` and `write`/verify; check the bit-bang path and
        the reload.
  - [ ] AXPKT loads, detects the AX88796B and passes the IRQ self-test on
        IRQ 2, 3 and 4.
  - [ ] Link and speed reporting at 10 and 100 Mb/s.
  - [ ] mTCP DHCP, PING and a large HTGET/FTP transfer; check that the
        PKTTOOL statistics show no overruns or errors.
  - [ ] Unload/reload, and the overflow recovery under a receive flood.
- [ ] **Respin the PCB as Rev. P3**:
  - [ ] Clock: a 1.8 V oscillator or a crystal per the ASIX reference
        design.
  - [ ] Decoder: label the 16V8 with the Revision 02 equations (or
        replace the PLD with discrete logic).
  - [ ] Optional: a pull-up/pull-down or DNI footprint on IRQ so the
        polarity can be set in hardware.
  - [ ] Optional: tie the 93C46 ORG pin to VCC so x16 is explicit.
  - [ ] Optional: put a ~1 k series resistor between the 93C46 DO and
        EEDIO, to limit current during the DI/DO bus turnaround.
  - [ ] Optional: decode SA5 in the PLD so the card uses 32 ports instead
        of 64.
  - [ ] Update the silkscreen revision, run ERC/DRC, and produce Gerbers
        and a BOM.

## Before fabrication and bring-up

- Review the schematic and board in a compatible EAGLE installation and run
  ERC and DRC. The layout has no explicit layer-19 unrouted wire segments in
  the imported XML, but this is not a substitute for a full connectivity and
  manufacturing review.
- Select and verify the regulator part number (U3 is identified generically
  in the CAD file), component ratings, connector footprint and backplate fit.
- Export and inspect fabrication files and a validated BOM before ordering.

No production Gerber set or verified BOM is present. The PLD source,
EEPROM tools and packet driver have been added since the SVN import (see
the TODO list for their test status).
