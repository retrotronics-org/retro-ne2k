# retro-ne2k top-level GNU Makefile (Open Watcom 2.0 toolchain)
#   make [all|clean]
# WATCOM defaults to /opt/owc2; override with: make WATCOM=/path/to/ow

SUBDIRS = driver tools/eeprom

.PHONY: all clean $(SUBDIRS)

all: $(SUBDIRS)

$(SUBDIRS):
	$(MAKE) -C $@

clean:
	for d in $(SUBDIRS); do $(MAKE) -C $$d clean || exit 1; done
