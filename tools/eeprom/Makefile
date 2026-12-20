# EEPROG (DOS EEPROM programmer) - GNU Makefile (Open Watcom wcc/wlink)
#   make            build eeprog.exe (16-bit DOS, 8088, small model)
#   make example    regenerate example.json and example.bin (needs python3)
#   make clean      remove build products
# WATCOM defaults to /opt/owc2; override with: make WATCOM=/path/to/ow

WATCOM ?= /opt/owc2
export WATCOM
BIN     = $(WATCOM)/binl

CC      = $(BIN)/wcc
LD      = $(BIN)/wlink
CFLAGS  = -q -bt=dos -0 -ms -os -s -wx -we -zq -i=$(WATCOM)/h
PYTHON ?= python3

.PHONY: all example clean

all: eeprog.exe

eeprog.exe: eeprog.o
	$(LD) option quiet system dos file $< name $@

eeprog.o: eeprog.c
	$(CC) $(CFLAGS) -fo=$@ $<

example:
	$(PYTHON) mkeeprom.py example > example.json
	$(PYTHON) mkeeprom.py build example.json -o example.bin

clean:
	rm -f eeprog.o eeprog.exe eeprog.err
