# AXPKT packet driver - GNU Makefile (Open Watcom wasm/wlink)
#   make            build axpkt.com
#   make clean      remove build products
# WATCOM defaults to /opt/owc2; override with: make WATCOM=/path/to/ow

WATCOM ?= /opt/owc2
export WATCOM
BIN     = $(WATCOM)/binl

AS      = $(BIN)/wasm
LD      = $(BIN)/wlink
ASFLAGS = -q -0 -we

.PHONY: all clean

all: axpkt.com

axpkt.com: axpkt.o
	$(LD) option quiet format dos com file $< name $@

axpkt.o: axpkt.asm
	$(AS) $(ASFLAGS) -fo=$@ $<

clean:
	rm -f axpkt.o axpkt.com axpkt.err axpkt.map
