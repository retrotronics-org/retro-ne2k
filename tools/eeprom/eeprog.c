/*
 * EEPROG - read / program the 93C46 EEPROM on an AX88796B card from DOS.
 *
 * Target: Tandy 1000 EX/HX PLUS-bus Ethernet card (8-bit ISA style bus),
 * any 8088 or later.  Build with Open Watcom (see makefile):
 *     wcl -q -bt=dos -0 -ms -os -fe=eeprog.exe eeprog.c
 *
 * The EEPROM is bit-banged through the AX88796B MII/EEPROM Management
 * Register (MEMR, page 0 offset 14h).  After the chip's own EEPROM loader
 * has finished, EECS/EECK/EEDIO are free for host use.  On this card the
 * 93C46 DI and DO pins are both tied to EEDIO, so MEMR.DIR switches the
 * pin between output (DIR=0, drive EEI) and input (DIR=1, sample EEO).
 *
 * Image files are 128 bytes, 64 words, low byte first (same layout as
 * tools/eeprom/mkeeprom.py with byte_order "le").
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <conio.h>
#include <dos.h>
#include <i86.h>

#define VERSION "1.0"

/* DP8390 / AX88796B registers */
#define R_CR     0x00
#define R_RSAR0  0x08
#define R_RSAR1  0x09
#define R_RBCR0  0x0A
#define R_RBCR1  0x0B
#define R_ISR    0x07
#define R_DCR    0x0E
#define R_IMR    0x0F
#define R_REER   0x0C       /* page 3 */
#define R_DATA   0x10
#define R_MEMR   0x14
#define R_DSR    0x17
#define R_RESET  0x1F

#define CR_STOP  0x21       /* page 0, abort DMA, stop */
#define CR_P3    0xE1       /* page 3, abort DMA, stop */
#define CR_RREAD 0x0A

#define ISR_RDC  0x40
#define ISR_RST  0x80

/* MEMR bits */
#define M_EECK   0x80
#define M_EEO    0x40
#define M_EEI    0x20
#define M_EECS   0x10
#define M_MDO    0x08
#define M_MDI    0x04
#define M_DIR    0x02       /* 1 = EEDIO/MDIO input */
#define M_MDC    0x01

#define PHY_ADDR 0x10       /* AX88796B internal PHY */
#define PHY_ID1  0x003B

/* 93C46 x16: start bit + 2-bit opcode + 6-bit address */
#define EE_WORDS 64
#define OP_READ  0x2
#define OP_WRITE 0x1
#define OP_EXT   0x0
#define EXT_EWEN 0x30
#define EXT_EWDS 0x00

#define SIG      0x5AA5

static unsigned io = 0x300;
static int force;
static int is_ax;
static unsigned char memr_save;
static unsigned short ee[EE_WORDS];

static volatile unsigned long far *bios_ticks =
    (volatile unsigned long far *)MK_FP(0x40, 0x6C);

static void die(const char *msg)
{
    fprintf(stderr, "eeprog: %s\n", msg);
    exit(1);
}

/* ------------------------------------------------------------------ */
/* Low-level 93C46 bit-bang                                            */

static unsigned char memr;  /* shadow of the MEMR output bits */

static void mw(unsigned char v)
{
    memr = v;
    outp(io + R_MEMR, v);
    inp(io + R_MEMR);       /* settle: >= 1 bus cycle (~1 us on ISA) */
}

static void clk_out(int bit)
{
    unsigned char v = (memr & ~(M_EEI | M_DIR | M_EECK)) | M_EECS;
    if (bit)
        v |= M_EEI;
    mw(v);
    mw(v | M_EECK);
    mw(v);
}

static void ee_select(void)
{
    mw(0);                  /* CS low, clock low, output */
    mw(M_EECS);
}

static void ee_deselect(void)
{
    mw(memr & ~(M_EECS | M_EECK));
    mw(0);
}

static void send_cmd(unsigned op, unsigned addr)
{
    int i;
    clk_out(1);
    clk_out(op & 2);
    clk_out(op & 1);
    for (i = 5; i >= 0; i--)
        clk_out((addr >> i) & 1);
}

static unsigned ee_read_word(unsigned addr)
{
    unsigned v = 0;
    int i;

    _disable();
    ee_select();
    /* Send the 9 command bits.  The last address bit is clocked in on the
     * rising edge, after which the 93C46 drives DO (the dummy 0) on the
     * shared EEDIO line.  Release our driver with the very next I/O write
     * (no settle read) to keep any contention (A0 = 1) to ~1 bus cycle;
     * DI and DO are tied directly on Rev. P2, as in the ASIX diagram. */
    clk_out(1);
    clk_out(1);
    clk_out(0);
    for (i = 5; i > 0; i--)
        clk_out((addr >> i) & 1);
    {
        unsigned char b = M_EECS | ((addr & 1) ? M_EEI : 0);
        mw(b);
        outp(io + R_MEMR, b | M_EECK);
        outp(io + R_MEMR, M_EECS | M_EECK | M_DIR);
        mw(M_EECS | M_DIR);
    }
    for (i = 0; i < 16; i++) {
        mw(M_EECS | M_DIR | M_EECK);
        mw(M_EECS | M_DIR);
        v = (v << 1) | ((inp(io + R_MEMR) & M_EEO) ? 1 : 0);
    }
    ee_deselect();
    _enable();
    return v;
}

static void ee_ext(unsigned ext)
{
    _disable();
    ee_select();
    send_cmd(OP_EXT, ext);
    ee_deselect();
    _enable();
}

/* call with interrupts disabled, CS low after the last data bit;
 * returns 0 ok, -1 timeout */
static int ee_wait_ready(void)
{
    unsigned long t0;
    unsigned spins = 0;

    mw(M_DIR);              /* release EEDIO; CS low >= 250 ns */
    mw(M_DIR | M_EECS);     /* CS high: DO shows busy (0) / ready (1) */
    _enable();
    t0 = *bios_ticks;
    for (;;) {
        if (inp(io + R_MEMR) & M_EEO)
            break;
        /* ~10 ms typical; give up after 3-4 BIOS ticks (~200 ms) */
        if (*bios_ticks - t0 > 3 || ++spins == 0) {
            ee_deselect();
            return -1;
        }
    }
    ee_deselect();
    return 0;
}

static int ee_write_word(unsigned addr, unsigned v)
{
    int i;

    _disable();
    ee_select();
    send_cmd(OP_WRITE, addr);
    for (i = 15; i >= 0; i--)
        clk_out((v >> i) & 1);
    mw(memr & ~(M_EECS | M_EECK | M_EEI));  /* CS low starts the cycle */
    return ee_wait_ready();
}

static void ee_read_all(unsigned short *buf)
{
    unsigned i;
    for (i = 0; i < EE_WORDS; i++)
        buf[i] = ee_read_word(i);
}

/* ------------------------------------------------------------------ */
/* Chip access                                                         */

/* MII management read of the internal PHY through MEMR (Linux mdio-bitbang
 * timing: data changes while MDC is low, PHY data is read after MDC falls) */
static void mii_out(int bit)
{
    unsigned char v = bit ? M_MDO : 0;
    outp(io + R_MEMR, v);
    outp(io + R_MEMR, v | M_MDC);
    outp(io + R_MEMR, v);
}

static int mii_in(void)
{
    outp(io + R_MEMR, M_DIR | M_MDC);
    outp(io + R_MEMR, M_DIR);
    return (inp(io + R_MEMR) & M_MDI) ? 1 : 0;
}

static unsigned phy_read(unsigned reg)
{
    unsigned v = 0;
    int i;

    _disable();
    for (i = 0; i < 32; i++)
        mii_out(1);
    mii_out(0);                 /* start 01 */
    mii_out(1);
    mii_out(1);                 /* read 10 */
    mii_out(0);
    for (i = 4; i >= 0; i--)
        mii_out((PHY_ADDR >> i) & 1);
    for (i = 4; i >= 0; i--)
        mii_out((reg >> i) & 1);
    mii_in();                   /* turnaround */
    for (i = 0; i < 16; i++)
        v = (v << 1) | mii_in();
    mii_in();                   /* idle */
    outp(io + R_MEMR, 0);
    _enable();
    return v;
}

static int pkt_driver_present(void)
{
    unsigned v;
    for (v = 0x60; v <= 0x80; v++) {
        char far *p = (char far *)_dos_getvect(v);
        if (p && _fmemcmp(p + 3, "PKT DRVR", 8) == 0)
            return v;
    }
    return 0;
}

/* reset the chip, detect an AX88796B; returns 0 if a DP8390 core answers */
static int chip_reset(void)
{
    unsigned char r, d;
    unsigned n;

    r = inp(io + R_RESET);
    d = inp(io + R_DSR);
    is_ax = 0;
    if (!(d & 0x08)) {          /* DSR bit 3 reads 0 only on the AX88796B */
        for (n = 0; n < 0xFFFF; n++) {
            d = inp(io + R_DSR);
            if (d & 0x08)
                break;
            if (d & 0x10) {     /* D_RDY */
                is_ax = 1;
                break;
            }
        }
        if (!(d & 0x08) && !is_ax)
            return -2;          /* looks like an AX88796B that never got ready */
    }
    if (!is_ax)
        outp(io + R_RESET, r);  /* generic NE2000 needs the write-back */
    for (n = 0; n < 0xFFFF; n++)
        if (inp(io + R_ISR) & ISR_RST)
            break;
    if (!(inp(io + R_ISR) & ISR_RST))
        return -1;
    outp(io + R_CR, CR_STOP);
    if ((inp(io + R_CR) & 0x3F) != CR_STOP)
        return -1;
    outp(io + R_IMR, 0);
    outp(io + R_ISR, 0xFF);
    return 0;
}

/* read the 32-byte station address PROM the chip loaded from the EEPROM;
 * returns 0 ok, -1 if remote DMA never completed */
static int read_prom(unsigned char *prom)
{
    unsigned i, n;

    outp(io + R_CR, CR_STOP);
    outp(io + R_DCR, is_ax ? 0x00 : 0x48);
    outp(io + R_ISR, ISR_RDC);
    outp(io + R_RSAR0, 0);
    outp(io + R_RSAR1, 0);
    outp(io + R_RBCR0, 32);
    outp(io + R_RBCR1, 0);
    outp(io + R_CR, CR_RREAD);
    for (i = 0; i < 32; i++)
        prom[i] = inp(io + R_DATA);
    for (n = 0; n < 0xFFFF; n++)
        if (inp(io + R_ISR) & ISR_RDC)
            break;
    n = inp(io + R_ISR) & ISR_RDC;
    outp(io + R_ISR, ISR_RDC);
    outp(io + R_CR, CR_STOP);
    return n ? 0 : -1;
}

/* returns 0 ok, -1 if the AX88796B did not report D_RDY afterwards */
static int reload_eeprom(void)
{
    unsigned long t0;

    outp(io + R_CR, CR_P3);
    outp(io + R_REER, 0x01);
    outp(io + R_CR, CR_STOP);
    t0 = *bios_ticks;
    while (*bios_ticks - t0 < 2)    /* the loader needs well under 1 tick */
        ;
    if (!is_ax)
        return 0;
    for (t0 = 0; t0 < 0xFFFFUL; t0++)
        if (inp(io + R_DSR) & 0x10)
            return 0;
    return -1;
}

static void begin_ee(void)
{
    mw(0);
}

static void end_ee(void)
{
    /* EECS/EECK are power-up straps (low = ISA mode): leave them low */
    outp(io + R_MEMR, memr_save & ~(M_EECS | M_EECK | M_DIR));
}

/* ------------------------------------------------------------------ */
/* Helpers                                                             */

static const char *phy_name[8] = {
    "auto (all)", "auto 100 FDX/HDX", "auto 10 FDX/HDX", "reserved",
    "forced 100 FDX", "forced 100 HDX", "forced 10 FDX", "forced 10 HDX"
};

static void print_mac(const unsigned char *m)
{
    printf("%02X:%02X:%02X:%02X:%02X:%02X", m[0], m[1], m[2], m[3], m[4], m[5]);
}

static void ee_mac(const unsigned short *w, unsigned char *m)
{
    int i;
    for (i = 0; i < 3; i++) {
        m[2 * i] = w[3 + i] & 0xFF;
        m[2 * i + 1] = w[3 + i] >> 8;
    }
}

static void decode(const unsigned short *w)
{
    unsigned char m[6];
    unsigned c = w[2];
    int i, any = 0;

    printf("EEPROM:\n");
    printf("  word0 signature   %04Xh %s\n", w[0],
           w[0] == SIG ? "ok" : "BAD - chip ignores the EEPROM");
    printf("  word1 word count  %u\n", w[1]);
    printf("  word2 config      %04Xh\n", c);
    printf("    phy mode        %s\n", phy_name[(c >> 8) & 7]);
    printf("    irq output      %s, active %s\n",
           (c & 0x20) ? "push-pull" : "open-drain",
           (c & 0x10) ? "high" : "low");
    printf("    NE2000 PROM sig '%c'\n", (c & 0x04) ? 'W' : 'B');
    if (c & 0xF8CB)
        printf("    reserved bits   %04Xh set\n", c & 0xF8CB);
    ee_mac(w, m);
    printf("  word3-5 MAC       ");
    print_mac(m);
    printf("\n");
    if (w[0] == SIG && (c & 0x30) != 0x30)
        printf("  note: IRQ is not push-pull/active-high; only drivers that set "
               "BTCR (AXPKT) will get interrupts. Recommended word2 = 0034h.\n");
    if (w[0] == 0xA55A)
        printf("  note: signature is byte-swapped (image built big-endian?)\n");
    for (i = 6; i < EE_WORDS; i++)
        if (w[i] != 0xFFFF) {
            if (!any++)
                printf("  user words:");
            printf(" %u=%04X", i, w[i]);
        }
    if (any)
        printf("\n");
}

static int show_prom(void)
{
    unsigned char prom[32], m[6];
    int i;

    if (read_prom(prom)) {
        printf("Chip PROM: remote DMA read did not complete\n");
        return -1;
    }
    for (i = 0; i < 6; i++)
        m[i] = prom[2 * i];
    printf("Chip PROM (loaded): MAC ");
    print_mac(m);
    printf(", signature '%c%c'\n",
           isprint(prom[28]) ? prom[28] : '?', isprint(prom[30]) ? prom[30] : '?');
    return 0;
}

static int parse_mac(const char *s, unsigned char *m)
{
    int i;
    for (i = 0; i < 6; i++) {
        char *e;
        unsigned long v;
        if (!isxdigit((unsigned char)s[0]))
            return -1;
        v = strtoul(s, &e, 16);
        if (v > 255 || e - s > 2)
            return -1;
        m[i] = (unsigned char)v;
        s = e;
        if (i < 5) {
            if (*s != ':' && *s != '-')
                return -1;
            s++;
        }
    }
    if (*s || (m[0] & 1))
        return -1;
    for (i = 0; i < 6; i++)
        if (m[i])
            return 0;
    return -1;
}

/* write the words that differ, then verify the whole array */
static int program(const unsigned short *img)
{
    unsigned short cur[EE_WORDS];
    unsigned i, nw = 0, bad = 0;

    ee_read_all(cur);
    ee_ext(EXT_EWEN);
    for (i = 0; i < EE_WORDS; i++) {
        if (cur[i] == img[i])
            continue;
        if (ee_write_word(i, img[i])) {
            ee_ext(EXT_EWDS);
            fprintf(stderr, "eeprog: write timeout at word %u\n", i);
            return -1;
        }
        nw++;
        printf("\rwrote %u word(s)", nw);
        fflush(stdout);
    }
    ee_ext(EXT_EWDS);
    printf("%swrote %u word(s), verifying... ", nw ? "\r" : "", nw);
    ee_read_all(cur);
    for (i = 0; i < EE_WORDS; i++)
        if (cur[i] != img[i]) {
            if (!bad++)
                printf("\n");
            printf("  word %2u: wrote %04X read %04X\n", i, img[i], cur[i]);
        }
    if (bad) {
        printf("VERIFY FAILED (%u words)\n", bad);
        return -1;
    }
    printf("ok\n");
    return 0;
}

static void usage(void)
{
    printf(
"EEPROG " VERSION " - AX88796B 93C46 EEPROM programmer\n"
"usage: EEPROG [-p io] [-f] command\n"
"  -p io        card I/O base (default 0x300)\n"
"  -f           force: skip AX88796B, packet driver and signature checks\n"
"commands:\n"
"  info         show the EEPROM contents and the loaded MAC (default)\n"
"  read FILE    save the 128-byte EEPROM image to FILE\n"
"  write FILE   program FILE (128 bytes, low byte first) and verify\n"
"  mac MAC      change only the MAC (xx:xx:xx:xx:xx:xx) and verify\n"
"  config HEX   change only word 2 (e.g. 0034) and verify\n"
"  reload       make the chip reload its configuration from the EEPROM\n"
"No packet driver may be using the card. After write/mac/config the chip\n"
"reloads the EEPROM; IRQ/PHY settings fully apply after a power cycle.\n");
    exit(1);
}

int main(int argc, char **argv)
{
    const char *cmd = "info", *arg = NULL;
    int i, rc = 0, v, have_cmd = 0;

    for (i = 1; i < argc; i++) {
        if ((argv[i][0] == '-' || argv[i][0] == '/') && argv[i][1] &&
            argv[i][2] == '\0') {
            switch (tolower((unsigned char)argv[i][1])) {
            case 'p': {
                char *e;
                unsigned long p;
                if (++i >= argc)
                    usage();
                p = strtoul(argv[i], &e, 16);
                if (e == argv[i] || *e || p < 0x100 || p > 0x3E0 || (p & 0x1F))
                    die("bad I/O base (hex 100-3E0, multiple of 20)");
                io = (unsigned)p;
                break;
            }
            case 'f':
                force = 1;
                break;
            default:
                usage();
            }
        } else if (argv[i][0] == '-' || argv[i][0] == '/') {
            usage();
        } else if (!have_cmd) {
            have_cmd = 1;
            cmd = argv[i];
            if (stricmp(cmd, "read") == 0 || stricmp(cmd, "write") == 0 ||
                stricmp(cmd, "mac") == 0 || stricmp(cmd, "config") == 0) {
                if (++i >= argc)
                    usage();
                arg = argv[i];
            }
        } else
            usage();
    }
    if (stricmp(cmd, "info") && stricmp(cmd, "read") && stricmp(cmd, "write") &&
        stricmp(cmd, "mac") && stricmp(cmd, "config") && stricmp(cmd, "reload"))
        usage();

    if ((v = pkt_driver_present()) != 0 && !force) {
        fprintf(stderr, "eeprog: a packet driver is loaded at 0x%02X; unload it "
                        "first (e.g. AXPKT -u) or use -f\n", v);
        return 1;
    }
    if ((v = chip_reset()) == -2)
        die("AX88796B did not report D_RDY after reset (clock/oscillator?)");
    if (v)
        die("no NE2000/AX88796B found at that I/O base");
    memr_save = inp(io + R_MEMR);
    v = is_ax ? phy_read(2) : 0;
    if (v == PHY_ID1)
        printf("AX88796B at 0x%03X, PHY ID %04X:%04X\n", io, v, phy_read(3));
    else {
        if (is_ax)
            printf("AX88796B status registers found, but PHY ID1 = %04Xh "
                   "(expected %04Xh)\n", v, PHY_ID1);
        if (!force)
            die("AX88796B not confirmed; EEPROM access is AX88796B specific "
                "(use -f to try anyway)");
        printf("warning: AX88796B not confirmed, continuing (-f)\n");
    }

    begin_ee();
    if (stricmp(cmd, "info") == 0) {
        ee_read_all(ee);
        end_ee();
        decode(ee);
        rc = show_prom();
    } else if (stricmp(cmd, "read") == 0) {
        FILE *f;
        unsigned char b[EE_WORDS * 2];
        ee_read_all(ee);
        for (i = 0; i < EE_WORDS; i++) {
            b[2 * i] = ee[i] & 0xFF;
            b[2 * i + 1] = ee[i] >> 8;
        }
        end_ee();
        if ((f = fopen(arg, "wb")) == NULL)
            die("cannot create file");
        if ((fwrite(b, 1, sizeof b, f) != sizeof b) | fclose(f))
            die("error writing file");
        decode(ee);
        printf("saved %u bytes to %s\n", (unsigned)sizeof b, arg);
    } else if (stricmp(cmd, "write") == 0) {
        FILE *f;
        unsigned char b[EE_WORDS * 2];
        size_t n;
        if ((f = fopen(arg, "rb")) == NULL) {
            end_ee();
            die("cannot open file");
        }
        memset(b, 0xFF, sizeof b);
        n = fread(b, 1, sizeof b, f);
        if (ferror(f) || fgetc(f) != EOF || ferror(f)) {
            fclose(f);
            end_ee();
            die("image file is larger than 128 bytes or unreadable");
        }
        fclose(f);
        if (n < 12 || (n & 1)) {
            end_ee();
            die("image must be 12..128 bytes, even length");
        }
        for (i = 0; i < EE_WORDS; i++)
            ee[i] = b[2 * i] | (b[2 * i + 1] << 8);
        decode(ee);
        if (ee[0] != SIG && !force) {
            end_ee();
            die("image signature is not 5AA5h (wrong byte order?); use -f to "
                "write it anyway");
        }
        rc = program(ee);
    } else if (stricmp(cmd, "mac") == 0 || stricmp(cmd, "config") == 0) {
        ee_read_all(ee);
        if (ee[0] != SIG || ee[1] < 6) {
            if (!force) {
                end_ee();
                die("EEPROM has no valid header; use 'write' with a full image");
            }
        }
        if (tolower((unsigned char)cmd[0]) == 'm') {
            unsigned char m[6];
            if (parse_mac(arg, m)) {
                end_ee();
                die("bad MAC (xx:xx:xx:xx:xx:xx, not multicast or zero)");
            }
            for (i = 0; i < 3; i++)
                ee[3 + i] = m[2 * i] | (m[2 * i + 1] << 8);
        } else {
            char *e;
            unsigned long c = strtoul(arg, &e, 16);
            if (e == arg || *e || c > 0xFFFF || (c & 0xF8CB) ||
                ((c >> 8) & 7) == 3) {
                end_ee();
                die("bad config word (bits 10:8 PHY mode except 3, 0020h, "
                    "0010h, 0004h)");
            }
            ee[2] = (unsigned short)c;
        }
        decode(ee);
        rc = program(ee);
    } else if (stricmp(cmd, "reload") != 0) {
        end_ee();
        usage();
    }
    end_ee();

    if (stricmp(cmd, "info") == 0 || stricmp(cmd, "read") == 0)
        ;
    else if (rc == 0) {
        if (reload_eeprom()) {
            printf("EEPROM reload: chip did not report D_RDY\n");
            rc = -1;
        } else if (show_prom())
            rc = -1;
    }
    return rc ? 1 : 0;
}
