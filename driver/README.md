# AXPKT - packet driver for the Tandy PLUS AX88796B card

A DOS packet driver (PD spec 1.09, class 1, functions basic + extended) for the
ASIX AX88796B running in 8-bit ISA mode. It uses only 8086 instructions, so it
runs on a Tandy 1000 EX/HX (8088).

```
AXPKT [-u] [-m xx:xx:xx:xx:xx:xx] [packet_int [irq [io_base]]]
      defaults: 0x60 3 0x300      (0x.. = hex, otherwise decimal)
  -u  unload the driver at packet_int
  -m  override the station address (use this while the EEPROM still holds
      the AA:BB:CC:DD:EE:FF placeholder; fix it permanently with
      tools/eeprom/EEPROG)
```

What it does differently from the stock NE2000 drivers:

* Sets DCR.WTS = 0 and uses byte I/O on the data port. No word mode.
* Writes BTCR (15h) = 30h, which makes the IRQ output push-pull and active
  high. The chip's power-on default, and the current EEPROM word 2 = 0000h,
  is open-drain and active low, so an ISA 8259 never sees an interrupt.
* At load time it triggers a remote-DMA-complete interrupt to check the IRQ
  works. If it does not, it refuses to load and says why.
* Sets the chip IMR to 0 on entry to the interrupt handler and re-arms it on
  exit, so the edge-triggered 8259 always gets a fresh edge.
* Prints the link speed and duplex from the AX88796B DSR register.

On machines with model byte FCh/F8h it treats the system as AT-class. There,
IRQ 2 becomes IRQ 9 and IRQs 8-15 go to the slave PIC. On anything else,
including Tandy machines, it uses a single PIC.

## Build

Open Watcom 2.0 (`wasm`/`wlink`, MASM-compatible syntax) via GNU Make:

```
make                     # -> axpkt.com
make clean
make WATCOM=/path/to/ow  # if Open Watcom is not in /opt/owc2
```

or run `make` from the repository root to build the driver and the tools.
A prebuilt `axpkt.com` is included.

## Tested

Tested only in QEMU `ne2k_isa` under FreeDOS 1.3 with mTCP: DHCP, ping, a
300 KB HTTP download (md5 verified), statistics, and unload/reload. QEMU does
not emulate the AX88796B-specific registers, so the driver runs in its generic
NE2000 mode there. The BTCR/DSR path still needs testing on the real card.
