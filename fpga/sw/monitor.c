// SPDX-License-Identifier: Apache-2.0
// Boot monitor for legend64 on the VC707. Runs in machine mode from block RAM.
//
// It checks the DDR3 memory and the FPU, brings up the Ethernet MAC, answers ARP and ping, and
// loads images into memory over UDP so that firmware, kernel and device tree arrive in seconds
// (see fpga/scripts/netload.py for the host side). Images can also be sent over the serial line.
//
// After the self-test it boots by itself: it fetches firmware, kernel and device tree from a TFTP
// server (TFTP_SERVER, files under legend64/) and starts the firmware. Any key during the three
// second countdown, or while it loads, stops that and gives the prompt; so does a failed fetch.
//
// Serial commands (115200 8N1):
//   i  status            m  memory test            f  floating-point check
//   b  boot from the TFTP server now
//   F  identify the configuration flash
//   U  fetch legend64/flash.img from the TFTP server and write it to the flash
//   R  reload the FPGA from its flash
//   d  initialise and level the DDR3 again (LiteDRAM builds)
//   L  load: 4-byte little-endian length, the image, 1-byte sum; stored at 0x8000_0000
//   g  jump to 0x8000_0000 (a0 = 0, a1 = 0)
//
// UDP loader, port 6464. Request and reply share a 24-byte header, little-endian:
//   u32 magic 'FBL1'   u8 command, 3 bytes zero   u32 sequence   u64 address   u32 length
//   command 1  write `length` bytes that follow to `address`
//   command 2  jump to `address`; the 8 bytes that follow are passed in a1 (a0 = 0)
//   command 3  no operation (probe)
//   command 4  read `length` bytes (at most 1400) at `address`; they follow the reply's header
//   command 5  write the `length` bytes at `address` (an image already loaded into memory, laid
//              out as the flash is seen at 0x6000_0000) to the flash; two u64 follow: the
//              offset in the flash, and flags (1: reload the FPGA afterwards, 2: do not insist
//              that an image for offset 0 looks like a bitstream). Acknowledged at once.
//   command 6  flash job status: four u32 follow the reply's header: state (0 none, 1 running,
//              2 done, 3 failed), blocks done, blocks in all, blocks that had to be written
// The reply is the same header with bit 7 set in the command. Any command but a probe also
// cancels the countdown to the network boot.
#include <stdint.h>
#include <stddef.h>

#define REG8(a)  (*(volatile uint8_t *)(a))
#define REG32(a) (*(volatile uint32_t *)(a))
#define REG64(a) (*(volatile uint64_t *)(a))
#define UART_THR   REG8(0x10000000)
#define UART_LSR   REG8(0x10000005)
#define LEDS       REG32(0x20000000)
#define STATUS     REG32(0x20000008)
#define CLOCK_BUILT REG32(0x2000000c)   // the clock the bitstream was built for
#define CLOCK_MEAS  REG32(0x20000014)   // the clock as the hardware measures it; 0 until it has
#define CLOCK_HZ    clock_hz()
// The core clock in hertz. The hardware times it against the board's reference, so a bitstream
// reclocked after it was built still gives the right answer; until the first measurement is in
// (a quarter of a second after reset) it is what the bitstream was built for.
static inline uint32_t clock_hz(void) { uint32_t m = CLOCK_MEAS; return m ? m : CLOCK_BUILT; }
#define BUILD_ID   REG32(0x20000010)
#define RECONFIG   REG32(0x20000018)
// the memory behind the cache: line reads and writes, the cycles they waited in all, the longest of each
#define MEM_RD_N   REG32(0x20000020)
#define MEM_RD_CYC REG32(0x20000024)
#define MEM_WR_N   REG32(0x20000028)
#define MEM_WR_CYC REG32(0x2000002c)
#define MEM_MAX    REG32(0x20000030)
#define FLASH_BASE 0x60000000UL
#define FLASH_SIZE 0x02000000UL
#define FL16(off)  (*(volatile uint16_t *)(FLASH_BASE + (off)))
#define FL64(off)  (*(volatile uint64_t *)(FLASH_BASE + (off)))
#define UPDATE_ADDR 0x90000000UL  // where an image for the flash is fetched to
#define MTIME      REG64(0x0200bff8)
#define ETH(r)     REG32(0x30000000 + (r))
enum { E_CTRL = 0x00, E_STATUS = 0x04, E_IRQ = 0x08, E_MAC_LO = 0x10, E_MAC_HI = 0x14,
       E_RX_BASE = 0x20, E_RX_SIZE = 0x28, E_RX_HEAD = 0x2c, E_RX_TAIL = 0x30,
       E_TX_BASE = 0x40, E_TX_SIZE = 0x48, E_TX_HEAD = 0x4c, E_TX_TAIL = 0x50, E_DROPPED = 0x60 };
#define ST_DDR_READY (1u << 16)
#define ST_DDR_SOFT  (1u << 17)   // LiteDRAM: the memory is initialised and levelled by sdram_init()
int sdram_init(void);             // LiteX's liblitedram, built from the LiteX sources (see Makefile)
#define DDR_BASE   0x80000000UL
// The board. -DSONATA: the lowRISC Sonata (fpga/rtl/legend64_sonata.sv): 8 MiB of HyperRAM, which
// repeats through the gigabyte the SoC decodes; no Ethernet, no flash, no DDR3 to level. The
// HyperRAM adapter's status is where the VC707's memory controller has its registers.
#ifdef SONATA
#define BOARD      "Sonata"
#define DDR_SIZE   0x00800000UL
#define NO_NET     1
#define NO_FLASH   1
#define NO_DDR_SOFT 1
#define LCD_FB     0x40004000UL            // the LCD's frame buffer: 160 x 128 pixels of 16 bits (RGB565), row by row
#define LCD_REG    REG64(0x4000e000)       // bit 0 the panel is initialised, bit 1 the hardware's test pattern; 63:32 frames sent
static int lcd_ok;
#define HR(i)      REG32(0x40000000 + 4 * (i))   // 0 ID0, 1 ID1, 2 CR0, 3 reads not answered, 4 writes with
                                                 // the additional latency, 5 reads answered from the write
                                                 // buffer, 6 controller cycles of the last write << 8 | read
#else
#define BOARD      "VC707"
#define DDR_SIZE   0x40000000UL
#endif
// the memory test's dense part: how much is written and read back whole (a build for simulation
// makes it small)
#ifndef MEMTEST_DENSE
#ifdef SONATA
#define MEMTEST_DENSE DDR_SIZE
#else
#define MEMTEST_DENSE (4UL << 20)
#endif
#endif

// The monitor's packet memory sits at the top of RAM, clear of anything it loads.
#define NET_BASE   0xbfe00000UL
#define RX_N       8
#define TX_N       4
struct desc { uint64_t addr; uint32_t len; uint32_t flags; };
#define RX_RING    ((volatile struct desc *)(NET_BASE))
#define TX_RING    ((volatile struct desc *)(NET_BASE + 0x100))
#define RX_BUF(i)  (NET_BASE + 0x10000 + 2048UL * (i))
#define TX_BUF     ((uint8_t *)(NET_BASE + 0x8000 + 2))

#ifdef SONATA
// The Sonata's network (the KSZ8851 behind the SPI host, further down): frames are built and received in the boot
// memory, the transmit one behind the five bytes the chip wants before it.
#undef TX_BUF
static uint8_t net_tx[1612], net_rx[1604];
#define TX_BUF     (net_tx + 5)
static const uint8_t my_mac[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01};
static const uint8_t my_ip[4] = {192, 168, 1, 240};
static int net_up;                  // the controller answered and is receiving
static int net_go;                  // the loader asks for the image in memory to be started (as 'g')
static struct { int pending; uint32_t off, flags; char name[64]; } nj;   // the loader asks for a file by TFTP
static uint32_t img_len;            // the image last loaded (what 'W', 'K', 'A' write to the flash and 'g' starts)
static void eth_init(void);
static void eth_stop(void);
static void eth_send(int len);
static void eth_poll(void);
static int  eth_link(void);
#else
static const uint8_t my_mac[6] = {0x02, 0x00, 0x00, 0xfa, 0xb1, 0xe5};
static const uint8_t my_ip[4] = {192, 168, 1, 51};
#endif
#ifndef TFTP_SERVER
#define TFTP_SERVER 192, 168, 1, 176
#endif
#ifndef TFTP_PORT
#define TFTP_PORT 69
#endif
static const uint8_t srv_ip[4] = {TFTP_SERVER};
static uint8_t srv_mac[6];
static int srv_known;
// what a TFTP boot loads; the first is entered with a1 = the address of the last
static const struct { const char *name; uint64_t addr; } boot_files[] = {
  {"legend64/fw_jump.bin",        0x80000000UL},
  {"legend64/Image",              0x80200000UL},
  {"legend64/legend64-vc707.dtb", 0x86000000UL},
};
static uint32_t n_arp, n_ping, n_rx, n_tx, n_load, rx_next, rx_tail, tx_next;

static void putch(int c) {
  if (c == '\n') putch('\r');
  while (!(UART_LSR & 0x20)) ;
  UART_THR = c;
}
void mon_putch(int c) { putch(c); }          // for the DDR3 initialisation code (ddr/glue.c)
static void puts_(const char *s) { while (*s) putch(*s++); }
static int getch_nb(void) { return (UART_LSR & 1) ? UART_THR : -1; }
static int getch(void) { int c; while ((c = getch_nb()) < 0) ; return c; }
static void puthex(uint64_t v, int digits) { for (int i = digits - 1; i >= 0; i--) putch("0123456789abcdef"[(v >> (4 * i)) & 15]); }
static void putdec(uint64_t v) {
  char b[24]; int n = 0;
  do { b[n++] = '0' + v % 10; v /= 10; } while (v);
  while (n) putch(b[--n]);
}

static void putsize(uint64_t bytes) {
  static const char *const unit[] = {" bytes", " KiB", " MiB", " GiB"};
  int u = 0;
  while (u < 3 && !(bytes & 1023)) { bytes >>= 10; u++; }
  putdec(bytes); puts_(unit[u]);
}

void trap_report(uint64_t cause, uint64_t epc, uint64_t tval) {
  puts_("\n*** trap: mcause="); puthex(cause, 16); puts_(" mepc="); puthex(epc, 16);
  puts_(" mtval="); puthex(tval, 16); puts_("\n");
}

// ---------------------------------------------------------------- memory test
static uint64_t mix(uint64_t x) { x ^= x >> 33; x *= 0xff51afd7ed558ccdULL; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ULL; return x ^ (x >> 33); }

static int memtest(void) {
  volatile uint64_t *m = (volatile uint64_t *)DDR_BASE;
  uint64_t bad = 0, t0 = MTIME;
  // dense: the first 4 MiB, far more than the 64 KiB cache, so every line goes out to DDR and back
  const uint64_t dense = MEMTEST_DENSE / 8;
  for (uint64_t i = 0; i < dense; i++) m[i] = mix(i);
  for (uint64_t i = 0; i < dense; i++) if (m[i] != mix(i)) { if (!bad++) { puts_("  first mismatch at "); puthex(DDR_BASE + 8 * i, 10); putch('\n'); } }
  puts_("  dense "); putsize(MEMTEST_DENSE); puts_(": "); putdec(bad); puts_(" errors\n");
  // sparse: one word every 4 KiB across the whole gigabyte, catches address aliasing
  uint64_t bad2 = 0, n2 = 0;
  // (not the pages the Ethernet rings and buffers are in: the MAC is already receiving into them)
#ifdef NO_NET
#define NET_PAGE(a) 0
#else
#define NET_PAGE(a) ((a) >= NET_BASE - DDR_BASE && (a) < NET_BASE - DDR_BASE + 0x20000)
#endif
  for (uint64_t a = 0; a < DDR_SIZE; a += 4096) if (!NET_PAGE(a)) n2++, m[(a + (mix(a) & 0xff8)) / 8] = mix(a ^ 0x5555);
  for (uint64_t a = 0; a < DDR_SIZE; a += 4096) if (!NET_PAGE(a) && m[(a + (mix(a) & 0xff8)) / 8] != mix(a ^ 0x5555)) { if (!bad2++) { puts_("  first mismatch at "); puthex(DDR_BASE + a, 10); putch('\n'); } }
  puts_("  sparse "); putsize(DDR_SIZE); puts_(", "); putdec(n2); puts_(" words: "); putdec(bad2); puts_(" errors\n");
  uint64_t bad3 = 0;
  volatile uint8_t *b = (volatile uint8_t *)(DDR_BASE + 0x100000);
  for (int i = 0; i < 4096; i++) b[i] = (uint8_t)(i * 7 + 3);
  for (int i = 0; i < 4096; i++) if (b[i] != (uint8_t)(i * 7 + 3)) bad3++;
  puts_("  byte access: "); putdec(bad3); puts_(" errors\n");
  puts_("  time: "); putdec((MTIME - t0) / (CLOCK_HZ / 1000)); puts_(" ms\n");
  return (bad | bad2 | bad3) != 0;
}

// ---------------------------------------------------------------- floating point
static int fpcheck(void) {
  volatile double a = 2.0, b = 3.0, c = 10.0;
  volatile float f = 0.1f;
  double s = __builtin_sqrt(a);
  double pi = 0, sign = 1;
  for (int k = 1; k < 2000; k++) { pi += sign * 4.0 / ((2.0 * k) * (2.0 * k + 1) * (2.0 * k + 2)); sign = -sign; }
  pi += b;
  uint64_t sb; uint32_t fb;
  __builtin_memcpy(&sb, &s, 8);
  float g = f * (float)c; __builtin_memcpy(&fb, &g, 4);
  int ok = sb == 0x3ff6a09e667f3bcdULL && fb == 0x3f800000u && (int64_t)(pi * 1e9) == 3141592653LL;
  puts_("  sqrt(2) = 0x"); puthex(sb, 16); puts_(", pi*1e9 = "); putdec((uint64_t)(pi * 1e9));
  puts_(ok ? "  OK\n" : "  WRONG\n");
  return !ok;
}

// ---------------------------------------------------------------- Ethernet
static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t rdle32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t rdle64(const uint8_t *p) { return rdle32(p) | (uint64_t)rdle32(p + 4) << 32; }

#ifndef SONATA
static void eth_init(void) {
  ETH(E_CTRL) = 0x100;                       // stop, ring positions to zero
  for (int i = 0; i < RX_N; i++) { RX_RING[i].addr = RX_BUF(i); RX_RING[i].len = 0; RX_RING[i].flags = 0; }
  for (int i = 0; i < TX_N; i++) { TX_RING[i].addr = 0; TX_RING[i].len = 0; TX_RING[i].flags = 0; }
  ETH(E_MAC_LO) = my_mac[0] | my_mac[1] << 8 | my_mac[2] << 16 | (uint32_t)my_mac[3] << 24;
  ETH(E_MAC_HI) = my_mac[4] | my_mac[5] << 8;
  ETH(E_RX_BASE) = (uint32_t)(uintptr_t)RX_RING; ETH(E_RX_BASE + 4) = 0; ETH(E_RX_SIZE) = RX_N;
  ETH(E_TX_BASE) = (uint32_t)(uintptr_t)TX_RING; ETH(E_TX_BASE + 4) = 0; ETH(E_TX_SIZE) = TX_N;
  rx_next = 0; tx_next = 0; rx_tail = RX_N - 1;
  ETH(E_RX_TAIL) = rx_tail;
  ETH(E_CTRL) = 3;
}
static void eth_stop(void) { ETH(E_CTRL) = 0x100; }

// send the frame built in TX_BUF and wait until the hardware has taken it
static void eth_send(int len) {
  volatile struct desc *d = &TX_RING[tx_next];
  d->addr = (uintptr_t)TX_BUF; d->len = len; d->flags = 0;
  tx_next = (tx_next + 1) % TX_N;
  ETH(E_TX_TAIL) = tx_next;
  for (uint64_t t0 = MTIME; !(d->flags & 1) && MTIME - t0 < CLOCK_HZ / 10; ) ;
  n_tx++;
}
#endif

static void arp_send(int reply, const uint8_t *dst_mac, const uint8_t *dst_ip) {
  uint8_t *t = TX_BUF;
  for (int i = 0; i < 6; i++) { t[i] = reply ? dst_mac[i] : 0xff; t[6 + i] = my_mac[i]; }
  t[12] = 0x08; t[13] = 0x06; t[14] = 0; t[15] = 1; t[16] = 8; t[17] = 0; t[18] = 6; t[19] = 4; t[20] = 0; t[21] = reply ? 2 : 1;
  for (int i = 0; i < 6; i++) { t[22 + i] = my_mac[i]; t[32 + i] = reply ? dst_mac[i] : 0; }
  for (int i = 0; i < 4; i++) { t[28 + i] = my_ip[i]; t[38 + i] = dst_ip[i]; }
  eth_send(42);
}

static uint16_t ip_checksum(const uint8_t *p, int n) {
  uint32_t s = 0;
  for (int i = 0; i < n; i += 2) s += rd16(p + i);
  while (s >> 16) s = (s & 0xffff) + (s >> 16);
  return ~s;
}

static void (*boot_entry)(uint64_t, uint64_t);
static uint64_t boot_arg;
static int loader_seen;             // the UDP loader was given something to do
static struct {
  uint32_t state, done, total, written;     // as command 6 reports them
  int      pending;
  uint64_t src, off, flags;
  uint32_t len;
} fj;

static void udp_loader(const uint8_t *r, int len) {
  const uint8_t *h = r + 42;
  if (len < 42 + 24 || rdle32(h) != 0x314c4246) return;   // 'FBL1'
  uint8_t cmd = h[4];
  uint64_t addr = rdle64(h + 12);
  uint32_t n = rdle32(h + 20);
  int extra = 0;                    // payload bytes in the reply
  if (cmd == 1 && 42 + 24 + (int)n <= len) {
    uint8_t *dst = (uint8_t *)addr;
    const uint8_t *src = h + 24;
    for (uint32_t i = 0; i < n; i++) dst[i] = src[i];
    n_load += n;
  } else if (cmd == 2 && len >= 42 + 32) {
    boot_entry = (void (*)(uint64_t, uint64_t))addr;
    boot_arg = rdle64(h + 24);
  } else if (cmd == 4 && n <= 1400) {
    const volatile uint8_t *src = (const volatile uint8_t *)addr;
    for (uint32_t i = 0; i < n; i++) TX_BUF[42 + 24 + i] = src[i];
    extra = n;
  } else if (cmd == 5 && len >= 42 + 40) {
    if (fj.state != 1 && !fj.pending) {
      fj.src = addr; fj.len = n; fj.off = rdle64(h + 24); fj.flags = rdle64(h + 32);
      fj.state = 1; fj.done = fj.total = fj.written = 0; fj.pending = 1;
    }
  } else if (cmd == 6) {
    const uint32_t v[4] = {fj.state, fj.done, fj.total, fj.written};
    for (int i = 0; i < 16; i++) TX_BUF[42 + 24 + i] = v[i / 4] >> (8 * (i % 4));
    extra = 16;
#ifdef SONATA
  } else if (cmd == 7) {            // the image at the start of memory is n bytes long; address 1: start it, as 'g'
    img_len = n; net_go = addr == 1;
  } else if (cmd == 8 && len > 42 + 24) {   // fetch the named file from the TFTP server: to the flash at `addr`
                                            // (n bit 2 instead: no file, the whole flash is erased)
    if (fj.state != 1 && !nj.pending) {     // (n bit 0: as the boot image), or (n bit 1) to memory, and start it
      int i = 0;
      for (; i < (int)sizeof nj.name - 1 && 42 + 24 + i < len && h[24 + i]; i++) nj.name[i] = h[24 + i];
      nj.name[i] = 0; nj.off = addr; nj.flags = n; nj.pending = 1;
      fj.state = 1; fj.done = fj.total = fj.written = 0;
    }
#endif
  } else if (cmd != 3) return;
  if (cmd != 3 && cmd != 6) loader_seen = 1;
  // reply: swap addresses and ports, echo the header with bit 7 set in the command
  uint8_t *t = TX_BUF;
  for (int i = 0; i < 6; i++) { t[i] = r[6 + i]; t[6 + i] = my_mac[i]; }
  t[12] = 0x08; t[13] = 0x00;
  for (int i = 14; i < 34; i++) t[i] = r[i];
  t[16] = (20 + 8 + 24 + extra) >> 8; t[17] = 20 + 8 + 24 + extra;
  t[22] = 64; t[24] = 0; t[25] = 0;
  for (int i = 0; i < 4; i++) { t[26 + i] = my_ip[i]; t[30 + i] = r[26 + i]; }
  uint16_t ck = ip_checksum(t + 14, 20);
  t[24] = ck >> 8; t[25] = ck;
  t[34] = r[36]; t[35] = r[37]; t[36] = r[34]; t[37] = r[35];
  t[38] = (8 + 24 + extra) >> 8; t[39] = 8 + 24 + extra; t[40] = 0; t[41] = 0;   // UDP checksum not used
  for (int i = 0; i < 24; i++) t[42 + i] = h[i];
  t[42 + 4] = cmd | 0x80;
  eth_send(42 + 24 + extra);
}

// ---------------------------------------------------------------- TFTP client (RFC 1350, 2347, 2348)
// an IPv4/UDP frame to the server: the caller has put `n` bytes of payload at TX_BUF + 42
static void udp_send(uint16_t sport, uint16_t dport, int n) {
  uint8_t *t = TX_BUF;
  for (int i = 0; i < 6; i++) { t[i] = srv_mac[i]; t[6 + i] = my_mac[i]; }
  t[12] = 0x08; t[13] = 0x00;
  t[14] = 0x45; t[15] = 0; t[16] = (20 + 8 + n) >> 8; t[17] = 20 + 8 + n;
  t[18] = 0; t[19] = 0; t[20] = 0x40; t[21] = 0; t[22] = 64; t[23] = 17; t[24] = 0; t[25] = 0;
  for (int i = 0; i < 4; i++) { t[26 + i] = my_ip[i]; t[30 + i] = srv_ip[i]; }
  uint16_t ck = ip_checksum(t + 14, 20);
  t[24] = ck >> 8; t[25] = ck;
  t[34] = sport >> 8; t[35] = sport; t[36] = dport >> 8; t[37] = dport;
  t[38] = (8 + n) >> 8; t[39] = 8 + n; t[40] = 0; t[41] = 0;   // UDP checksum not used
  eth_send(42 + n);
}

enum { TFTP_BLKSIZE = 1400 };
static struct {
  int      active, done, failed;
  uint16_t my_port, srv_port;       // the server answers from a port of its own choosing
  uint16_t next;                    // the data block expected
  uint32_t blksize;
  uint8_t  *dst;
  uint32_t got;
  int      progress;                // something arrived since the last look
  // to the flash (Sonata): the data gathers at dst; at 64 KiB, or at the end, flush is set and the block is not
  // acknowledged until tftp_get has written what gathered to the flash (the server waits, and says it again)
  int      sink, flush, last;
  uint32_t in_buf;
  uint32_t tsize;                   // the file's length, if the server said (RFC 2349); else 0
} tf;
static int tf_want_sink;
static int tf_sink(void);

static void tftp_ack(uint16_t block) {
  uint8_t *t = TX_BUF + 42;
  t[0] = 0; t[1] = 4; t[2] = block >> 8; t[3] = block;
  udp_send(tf.my_port, tf.srv_port, 4);
}

static void tftp_rrq(const char *name) {
  static const char opts[] = "octet\0blksize\0" "1400\0tsize\0" "0";   // mode; the block size wanted; and how long is the file?
  uint8_t *t = TX_BUF + 42;
  int n = 0;
  t[n++] = 0; t[n++] = 1;
  do t[n++] = *name; while (*name++);
  for (unsigned i = 0; i < sizeof opts; i++) t[n++] = opts[i];
  udp_send(tf.my_port, TFTP_PORT, n);
}

// a UDP datagram from the server to the transfer's port: p is the TFTP packet, n its length
static void tftp_rx(const uint8_t *p, int n, uint16_t sport) {
  if (!tf.active || tf.done || tf.failed || tf.flush || n < 4) return;
  uint16_t op = rd16(p), block = rd16(p + 2);
  if (tf.srv_port && sport != tf.srv_port) return;
  if (op == 5) {                                            // error: code, then a message
    puts_(" server says: ");
    for (int i = 4; i < n && p[i]; i++) putch(p[i]);
    tf.failed = 1;
  } else if (op == 6 && tf.next == 1 && !tf.srv_port) {     // option acknowledgement
    tf.srv_port = sport;
    for (int i = 2; i + 8 < n; ) {                          // "blksize\0<digits>\0"
      int is_blk = p[i] == 'b' && p[i + 1] == 'l' && p[i + 2] == 'k', is_ts = p[i] == 't' && p[i + 1] == 's';
      while (i < n && p[i]) i++;
      i++;
      uint32_t v = 0;
      while (i < n && p[i]) v = v * 10 + (p[i++] - '0');
      i++;
      if (is_blk && v >= 8 && v <= TFTP_BLKSIZE) tf.blksize = v;
      if (is_ts) tf.tsize = v;
    }
    tftp_ack(0);
    tf.progress = 1;
  } else if (op == 3) {
    if (!tf.srv_port) tf.srv_port = sport;                  // a server without options: 512-byte blocks
    if (block == tf.next) {
      const uint8_t *src = p + 4;
      for (int i = 0; i < n - 4; i++) tf.dst[(tf.sink ? tf.in_buf : tf.got) + i] = src[i];
      tf.got += n - 4; tf.in_buf += n - 4;
      tf.next++;
      tf.progress = 1;
      if (tf.sink) {
        tf.last = (uint32_t)(n - 4) < tf.blksize;
        if (tf.last || tf.in_buf >= 0x10000) { tf.flush = 1; return; }
      } else if ((uint32_t)(n - 4) < tf.blksize) tf.done = 1;
    }
    tftp_ack(tf.next - 1);                                  // also repeats the last one for a duplicate
  }
}

// a frame received: r, len bytes without the checksum
static void eth_rx(const uint8_t *r, int len) {
  n_rx++;
  int for_me = len >= 34 && r[30] == my_ip[0] && r[31] == my_ip[1] && r[32] == my_ip[2] && r[33] == my_ip[3];
  if (len >= 42 && rd16(r + 12) == 0x0806 && rd16(r + 20) == 1 &&
      r[38] == my_ip[0] && r[39] == my_ip[1] && r[40] == my_ip[2] && r[41] == my_ip[3]) {
    arp_send(1, r + 22, r + 28);
    n_arp++;
  } else if (len >= 42 && rd16(r + 12) == 0x0806 && rd16(r + 20) == 2 &&
             r[28] == srv_ip[0] && r[29] == srv_ip[1] && r[30] == srv_ip[2] && r[31] == srv_ip[3]) {
    for (int i = 0; i < 6; i++) srv_mac[i] = r[22 + i];     // the reply to our request for the server
    srv_known = 1;
  } else if (for_me && rd16(r + 12) == 0x0800 && r[14] == 0x45 && r[23] == 1 && len >= 42 && r[34] == 8) {
    int total = 14 + rd16(r + 16);
    if (total <= len && total <= 1514) {
      uint8_t *t = TX_BUF;
      for (int i = 0; i < total; i++) t[i] = r[i];
      for (int i = 0; i < 6; i++) { t[i] = r[6 + i]; t[6 + i] = my_mac[i]; }
      for (int i = 0; i < 4; i++) { t[26 + i] = r[30 + i]; t[30 + i] = r[26 + i]; }
      t[34] = 0;                                   // echo reply; adjust the checksum for type 8 -> 0
      uint32_t ck = rd16(r + 36) + 0x0800u;
      ck = (ck & 0xffff) + (ck >> 16);
      t[36] = ck >> 8; t[37] = ck;
      eth_send(total);
      n_ping++;
    }
  } else if (for_me && rd16(r + 12) == 0x0800 && r[14] == 0x45 && r[23] == 17 && len >= 42 && rd16(r + 36) == 6464) {
    udp_loader(r, len);
  } else if (for_me && rd16(r + 12) == 0x0800 && r[14] == 0x45 && r[23] == 17 && len >= 46 && tf.active &&
             rd16(r + 36) == tf.my_port && r[26] == srv_ip[0] && r[27] == srv_ip[1] && r[28] == srv_ip[2] && r[29] == srv_ip[3]) {
    int n = rd16(r + 38) - 8;
    if (n >= 4 && 42 + n <= len) tftp_rx(r + 42, n, rd16(r + 34));
  }
}
#ifndef SONATA
static void eth_poll(void) {
  volatile struct desc *d = &RX_RING[rx_next];
  if (!(d->flags & 1)) return;
  eth_rx((const uint8_t *)(RX_BUF(rx_next) + 2), d->len);
  // give the descriptor back
  d->flags = 0;
  rx_next = (rx_next + 1) % RX_N;
  rx_tail = (rx_tail + 1) % RX_N;
  ETH(E_RX_TAIL) = rx_tail;
}
#endif

// ---------------------------------------------------------------- monitor
static void status(void) {
  uint32_t st = STATUS, es = ETH(E_STATUS);
  puts_("  clock "); putdec(CLOCK_HZ); puts_(CLOCK_MEAS ? " Hz measured (built for " : " Hz (built for ");
  putdec(CLOCK_BUILT); puts_("), build "); puthex(BUILD_ID, 8);
#ifdef SONATA
  (void)es;
  puts_("\n  HyperRAM "); putsize(DDR_SIZE); puts_((st >> 16) & 1 ? ", ready" : ", NOT ready");
  puts_(": ID0 "); puthex(HR(0), 4); puts_(" ID1 "); puthex(HR(1), 4); puts_(" CR0 "); puthex(HR(2), 4);
  puts_(", "); putdec(HR(3)); puts_(" reads not answered, "); putdec(HR(4)); puts_(" writes with the additional latency");
  puts_("\n  "); putdec(HR(5)); puts_(" reads from the write buffer; last read "); putdec(HR(6) & 0xff);
  puts_(", last write "); putdec(HR(6) >> 8 & 0xff); puts_(" cycles on the bus");
  { uint64_t l = LCD_REG;
    puts_("\n  LCD frame buffer: "); puts_(lcd_ok ? "OK" : "FAILED"); puts_(l & 1 ? ", panel initialised, " : ", panel not yet initialised, ");
    putdec(l >> 32); puts_(" frames sent"); if (l & 2) puts_(", TEST PATTERN"); }
  puts_("\n  ethernet 02:00:00:00:00:01 192.168.1.240, "); puts_(!net_up ? "controller not running" : eth_link() ? "link up" : "link down");
  puts_("; frames rx "); putdec(n_rx); puts_(" tx "); putdec(n_tx); puts_(", arp "); putdec(n_arp); puts_(", ping "); putdec(n_ping);
  puts_(", loaded "); putdec(n_load); puts_(" bytes");
#else
  puts_(", DDR3 "); puts_((st >> 16) & 1 ? "calibrated" : "NOT calibrated");
  puts_("\n  ethernet 02:00:00:fa:b1:e5 192.168.1.51, link "); puts_(es & 1 ? "up" : "down");
  puts_(", pcs 0x"); puthex(es >> 16, 4);
#endif
  {
    unsigned rn = MEM_RD_N, rc = MEM_RD_CYC, wn = MEM_WR_N, wc = MEM_WR_CYC, mx = MEM_MAX;
    puts_("\n  memory: "); putdec(rn); puts_(" line reads, "); putdec(rn ? (10 * (unsigned long)rc / rn) / 10 : 0); puts_(".");
    putdec(rn ? (10 * (unsigned long)rc / rn) % 10 : 0); puts_(" cycles each (longest "); putdec(mx & 0xffff);
    puts_("); "); putdec(wn); puts_(" writes, "); putdec(wn ? (10 * (unsigned long)wc / wn) / 10 : 0); puts_(".");
    putdec(wn ? (10 * (unsigned long)wc / wn) % 10 : 0); puts_(" cycles each (longest "); putdec(mx >> 16); puts_(")");
  }
#ifdef NO_NET
  putch('\n');
  return;
#endif
  puts_("\n  frames rx "); putdec(n_rx); puts_(" tx "); putdec(n_tx); puts_(" dropped "); putdec(ETH(E_DROPPED));
  puts_(", arp "); putdec(n_arp); puts_(", ping "); putdec(n_ping); puts_(", loaded "); putdec(n_load); puts_(" bytes\n");
}

#ifndef SONATA
static uint32_t img_len;      // the image last loaded over the serial line
#endif
static void serial_load(void) {
  uint32_t len = 0;
  for (int i = 0; i < 4; i++) len |= (uint32_t)getch() << (8 * i);
  volatile uint8_t *p = (volatile uint8_t *)DDR_BASE;
  uint8_t sum = 0;
  for (uint32_t i = 0; i < len; i++) { uint8_t c = getch(); p[i] = c; sum += c; }
  uint8_t want = getch();
  puts_("loaded "); putdec(len); puts_(sum == want ? " bytes, sum OK\n" : " bytes, SUM MISMATCH\n");
  img_len = sum == want ? len : 0;
}

// A device tree handed to the next stage is given this machine's clock: the timebase and the
// CPU's clock frequency, the properties of /cpus and of its children, are overwritten in place
// with the measured clock. So one device tree serves a bitstream at any clock.
static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static int name_is(const uint8_t *p, const char *s) { while (*s) if (*p++ != (uint8_t)*s++) return 0; return *p == 0; }
static void fdt_set_clock(uint64_t addr, uint32_t hz) {
  uint8_t *fdt = (uint8_t *)addr;
  if (addr < DDR_BASE || (addr & 3) || be32(fdt) != 0xd00dfeed) return;
  uint32_t total = be32(fdt + 4), strs = be32(fdt + 12);
  uint8_t *p = fdt + be32(fdt + 8), *end = fdt + total;
  int depth = 0, cpus = 0, n = 0;       // cpus: the depth of the /cpus node while inside it
  while (p + 4 <= end) {
    uint32_t tok = be32(p); p += 4;
    if (tok == 1) {                                        // a node begins: its name, padded
      depth++;
      if (depth == 2 && name_is(p, "cpus")) cpus = depth;
      while (p < end && *p) p++;
      p = (uint8_t *)(((uint64_t)p + 4) & ~3UL);
    } else if (tok == 2) {                                 // a node ends
      if (depth == cpus) cpus = 0;
      depth--;
    } else if (tok == 3) {                                 // a property: length, name, value
      uint32_t len = be32(p); const uint8_t *nm = fdt + strs + be32(p + 4);
      p += 8;
      if (cpus && len == 4 && (name_is(nm, "timebase-frequency") || name_is(nm, "clock-frequency"))) {
        p[0] = hz >> 24; p[1] = hz >> 16; p[2] = hz >> 8; p[3] = hz; n++;
      }
      p += (len + 3) & ~3u;
    } else if (tok != 4) break;                            // the end, or not a device tree
  }
  puts_("device tree: clock "); putdec(hz); puts_(" Hz in "); putdec(n); puts_(" properties\n");
}

static void boot(void (*entry)(uint64_t, uint64_t), uint64_t arg) {
  fdt_set_clock(arg, CLOCK_HZ);
  puts_("\njumping to 0x"); puthex((uint64_t)entry, 10); puts_(" a1=0x"); puthex(arg, 10); putch('\n');
  eth_stop();                                  // no DMA into memory the next stage owns
  while (!(UART_LSR & 0x40)) ;                 // let the last character out
  // Through a volatile pointer: with the entry a constant (the 'g' command), GCC 14 at -O2 took the call
  // for unreachable and made the wait above a loop with no exit -- the monitor printed "jumping" and hung.
  void (*volatile go)(uint64_t, uint64_t) = entry;
  go(0, arg);
}

// Wait up to `ms` for *flag, serving the network meanwhile. Returns 0 when the flag is set,
// 1 on time-out, 2 if a key was pressed or the UDP loader was told to start something.
static int wait_for(const int *flag, uint32_t ms) {
  uint64_t t0 = MTIME, ticks = (uint64_t)(CLOCK_HZ / 1000) * ms;
  while (!(flag && *flag)) {
    eth_poll();
    if (boot_entry || loader_seen || getch_nb() >= 0) return 2;
    if (MTIME - t0 >= ticks) return 1;
  }
  return 0;
}

// ---------------------------------------------------------------- configuration flash
// Micron G18 (Intel command set): 256 KiB blocks that power up locked, programmed through a
// 512-word buffer, one 1 KiB programming region at a time.
enum { FL_BLOCK = 0x40000, FL_REGION = 0x400 };

static void flash_id(void) {
  FL16(0) = 0x90;
  uint16_t man = FL16(0), dev = FL16(2);
  FL16(0) = 0x98;
  uint16_t q = FL16(0x20), r = FL16(0x22), y = FL16(0x24), set = (FL16(0x26) & 0xff) | (FL16(0x28) & 0xff) << 8, size = FL16(0x4e);
  FL16(0) = 0xff;
  puts_("  flash: manufacturer "); puthex(man, 4); puts_(" device "); puthex(dev, 4);
  if (q == 'Q' && r == 'R' && y == 'Y') {
    puts_(", CFI command set "); puthex(set, 4); puts_(", "); putdec(1u << ((size & 0xff) - 20)); puts_(" MiB");
  } else puts_(", no CFI answer");
  puts_(", first words "); puthex(FL64(0), 16); putch('\n');
}

// wait for the operation in the block at `b`; 0 if it ended without an error
static int flash_wait(uint32_t b, uint32_t ms) {
  uint64_t t0 = MTIME, ticks = (uint64_t)(CLOCK_HZ / 1000) * ms;
  for (;;) {
    uint16_t st = FL16(b);
    if (st & 0x80) {
      if (!(st & 0x3a)) return 0;
      FL16(b) = 0x50;
      puts_("\n  flash error, status "); puthex(st, 2); puts_(" at "); puthex(b, 7); putch('\n');
      return 1;
    }
    if (MTIME - t0 >= ticks) { puts_("\n  flash time-out at "); puthex(b, 7); putch('\n'); return 1; }
    eth_poll();
  }
}

static int flash_same(uint32_t off, const uint64_t *src, uint32_t n) {
  for (uint32_t i = 0; i < n; i += 8) if (FL64(off + i) != src[i / 8]) return 0;
  return 1;
}

// Make the flash from `off` equal to the `len` bytes at `src`. Only the blocks that differ are
// erased and written, so an interrupted update can simply be run again.
static int flash_update(const uint64_t *src, uint32_t len, uint32_t off, int force) {
  int ok = 0;
  if ((len & 7) || (off & (FL_BLOCK - 1)) || !len || off >= FLASH_SIZE || len > FLASH_SIZE - off) {
    puts_("  bad offset or length\n"); goto out;
  }
  if (off == 0 && !force) {         // the synchronisation word aa995566, as it lies in the flash
    int sync = 0;
    const uint8_t *p = (const uint8_t *)src;
    for (uint32_t i = 0; i + 4 <= 1024 && i + 4 <= len; i += 2)
      if (p[i] == 0x99 && p[i + 1] == 0x55 && p[i + 2] == 0x66 && p[i + 3] == 0xaa) sync = 1;
    if (!sync) { puts_("  not a bitstream image: refused\n"); goto out; }
  }
  fj.total = (len + FL_BLOCK - 1) / FL_BLOCK; fj.done = fj.written = 0;
  puts_("  flash "); puthex(off, 7); puts_(" + "); putdec(len); puts_(" bytes: ");
  FL16(0) = 0xff;
  for (uint32_t b = 0; b < len; b += FL_BLOCK, fj.done++) {
    uint32_t n = len - b < FL_BLOCK ? len - b : FL_BLOCK, fb = off + b;
    const uint64_t *s = src + b / 8;
    if (flash_same(fb, s, n)) { putch('.'); continue; }
    FL16(fb) = 0x60; FL16(fb) = 0xd0;                       // unlock
    FL16(fb) = 0x20; FL16(fb) = 0xd0;                       // erase
    if (flash_wait(fb, 30000)) goto out;
    for (uint32_t r = 0; r < n; r += FL_REGION) {
      uint32_t m = n - r < FL_REGION ? n - r : FL_REGION, blank = 1;
      const uint16_t *w = (const uint16_t *)s + r / 2;
      for (uint32_t i = 0; i < m / 2; i++) if (w[i] != 0xffff) blank = 0;
      if (blank) continue;
      FL16(fb) = 0x50;
      FL16(fb) = 0xe9; FL16(fb) = m / 2 - 1;
      for (uint32_t i = 0; i < m / 2; i++) FL16(fb + r + 2 * i) = w[i];
      FL16(fb) = 0xd0;
      if (flash_wait(fb, 5000)) goto out;
    }
    FL16(fb) = 0xff;
    if (!flash_same(fb, s, n)) { puts_("\n  verify failed at "); puthex(fb, 7); putch('\n'); goto out; }
    fj.written++;
    putch('W');
  }
  puts_(" done, "); putdec(fj.written); puts_(" of "); putdec(fj.total); puts_(" blocks written\n");
  ok = 1;
out:
  FL16(0) = 0xff;
  return ok;
}

static void reconfigure(void) {
  puts_("reloading the FPGA from flash\n");
  eth_stop();
  while (!(UART_LSR & 0x40)) ;
  RECONFIG = 0x49505247;
  for (;;) ;
}

#ifdef SONATA
static void flash_job(void);
#else
static void flash_job(void) {
  fj.pending = 0;
  int ok = flash_update((const uint64_t *)fj.src, fj.len, fj.off, (fj.flags >> 1) & 1);
  fj.state = ok ? 2 : 3;
  if (ok && (fj.flags & 1)) {
    for (uint64_t t0 = MTIME; MTIME - t0 < 3 * (uint64_t)CLOCK_HZ; ) eth_poll();   // the host reads the result
    reconfigure();
  }
}
#endif

static int selftest_failed;

static int tftp_get(const char *name, uint64_t addr) {
  static uint16_t port = 0x6c00;
  puts_("  "); puts_(name); puts_(" -> 0x"); puthex(addr, 8); puts_(": ");
  __builtin_memset(&tf, 0, sizeof tf);
  tf.my_port = ++port; tf.next = 1; tf.blksize = 512; tf.dst = (uint8_t *)addr; tf.active = 1; tf.sink = tf_want_sink;
  uint64_t t0 = MTIME;
  int tries = 0, why = 0;
  tftp_rrq(name);
  while (!tf.done && !tf.failed) {
    tf.progress = 0;
    why = wait_for(&tf.progress, 1000);
    if (why == 2) break;
    if (why == 1) {                                         // nothing for a second: say it again
      if (++tries == 6) break;
      if (tf.srv_port) tftp_ack(tf.next - 1); else tftp_rrq(name);
    } else {
      tries = 0;
#ifdef SONATA
      if (tf.flush) {
        if (tf_sink()) { tf.failed = 1; break; }
        if (tf.last) tf.done = 1;
        tf.flush = 0; tftp_ack(tf.next - 1);
      }
#endif
    }
  }
  tf.active = 0;
  if (tf.done) {
    putdec(tf.got); puts_(" bytes in "); putdec((MTIME - t0) / (CLOCK_HZ / 1000)); puts_(" ms\n");
    return 0;
  }
  puts_(tf.failed ? "\n" : why == 2 ? "interrupted\n" : "no answer\n");
  return 1;
}

static int tftp_server(void) {
  srv_known = 0;
  for (int i = 0; i < 4 && !srv_known; i++) {
    arp_send(0, 0, srv_ip);
    if (wait_for(&srv_known, 500) == 2) { puts_("  interrupted\n"); return 0; }
  }
  if (!srv_known) puts_("  no ARP reply from the server\n");
  return srv_known;
}

static void tftp_flash(void) {
  if (!tftp_server() || tftp_get("legend64/flash.img", UPDATE_ADDR)) return;
  while (tf.got & 7) ((uint8_t *)UPDATE_ADDR)[tf.got++] = 0xff;
  flash_update((const uint64_t *)UPDATE_ADDR, tf.got, 0, 0);
}

// fetch the boot files and start the first; returns only if that could not be done
static void tftp_boot(void) {
  puts_("TFTP boot from "); putdec(srv_ip[0]); putch('.'); putdec(srv_ip[1]); putch('.'); putdec(srv_ip[2]); putch('.'); putdec(srv_ip[3]); putch('\n');
  if (!tftp_server()) return;
  const int n = sizeof boot_files / sizeof boot_files[0];
  for (int i = 0; i < n; i++) if (tftp_get(boot_files[i].name, boot_files[i].addr)) return;
  boot_entry = (void (*)(uint64_t, uint64_t))boot_files[0].addr;
  boot_arg = boot_files[n - 1].addr;
}

// Start what is in memory. A device tree loaded with the image, 0x1f0000 into memory (just below where the
// kernel goes), is passed on.
// An image may begin with a descriptor -- "L64B", then where its payload goes, where to enter and what to pass
// in a1, 32 bits each -- as scripts/mkboot.py writes: the payload is moved there first. (For a kernel that
// executes in place from the flash: only OpenSBI and the device tree are in memory, at its top.)
static void go_image(void) {
  const uint8_t *f = (const uint8_t *)DDR_BASE;
  if (f[0] == 'L' && f[1] == '6' && f[2] == '4' && f[3] == 'B' && img_len > 16) {
    uint32_t to = f[4] | f[5] << 8 | f[6] << 16 | (uint32_t)f[7] << 24, entry = f[8] | f[9] << 8 | f[10] << 16 | (uint32_t)f[11] << 24,
             a1 = f[12] | f[13] << 8 | f[14] << 16 | (uint32_t)f[15] << 24, n = img_len - 16;
    uint8_t *d = (uint8_t *)(uint64_t)to;
    // Downwards (the payload goes above where it lies), and through a buffer here in the boot memory: source and
    // destination can fall on the same lines of a small direct-mapped cache, and byte by byte each access then
    // throws the other's line out (341 KiB took two seconds).
    uint8_t buf[512];
    for (uint32_t done = 0; done < n; ) {
      uint32_t c = n - done < sizeof buf ? n - done : sizeof buf, at = n - done - c;
      for (uint32_t i = 0; i < c; i++) buf[i] = f[16 + at + i];
      for (uint32_t i = 0; i < c; i++) d[at + i] = buf[i];
      done += c;
    }
    boot((void (*)(uint64_t, uint64_t))(uint64_t)entry, a1);
    return;
  }
  uint64_t dt = DDR_BASE + 0x1f0000;
  boot((void (*)(uint64_t, uint64_t))DDR_BASE, be32((const uint8_t *)dt) == 0xd00dfeed ? dt : 0);
}

#ifdef SONATA
// ---------------------------------------------------------------- the board's serial flash (W25Q256, 32 MiB)
// One byte at a time through the SPI register beside the HyperRAM status (legend64_sonata.sv). The boot image is
// kept as a header in the first page (magic, length, 32-bit sum of the bytes) and the image from 0x1000 on;
// 'W' writes the image last loaded over the serial line, 'b' reads it back into memory and starts it, and after
// reset it is started by itself if the header is there and no key is pressed.
#define SPI_DATA   REG32(0x40000040)
#define SPI_CTL    REG32(0x40000044)
#define SPI_DIV    1                       /* sck = clk / 4 */
#define SF_MAGIC   0x5334364cu             /* "L64S" */
#define SF_DATA    0x1000u
static uint8_t spi(uint8_t b) { SPI_DATA = b; return (uint8_t)SPI_DATA; }
static uint32_t sf_quad;                   // line reads use the quad-output command (SPI_CTL bit 1): set once QE is seen
static void spi_sel(int on) { SPI_CTL = (SPI_DIV << 8) | sf_quad << 1 | (on ? 0 : 1); }
// The cache's line reads from the flash are four bits a clock (command 6C: 352 clocks a line against 1104) if the
// flash's QE bit is set -- status register 2 bit 1, kept by the flash itself. It is only read here; 'Q' sets it.
static int sf_qe(void) { spi_sel(1); spi(0x35); uint8_t s2 = spi(0); spi_sel(0); return (s2 >> 1) & 1; }
static void sflash_quad_init(void) {
  spi_sel(1); spi(0x9f); uint32_t id = spi(0) << 16; id |= spi(0) << 8; id |= spi(0); spi_sel(0);
  sf_quad = id == 0xef4019 && sf_qe();
  spi_sel(0);                              // (writes the mode)
  puts_(sf_quad ? "  flash: four data lines for the cache's reads\n" : "  flash: one data line for the cache's reads ('Q' sets the flash's QE bit for four)\n");
}
static void sf_addr(uint8_t cmd, uint32_t a) { spi(cmd); spi(a >> 24); spi(a >> 16); spi(a >> 8); spi(a); }
static uint32_t sflash_id(void) {
  spi_sel(1); spi(0x9f); uint32_t id = spi(0) << 16; id |= spi(0) << 8; id |= spi(0); spi_sel(0);
  puts_("  flash ID "); puthex(id, 6); puts_(id == 0xef4019 ? " (W25Q256)\n" : "\n");
  return id;
}
static void sf_wait(void) { uint8_t st; do { spi_sel(1); spi(0x05); st = spi(0); spi_sel(0); } while (st & 1); }
static void sf_wren(void) { spi_sel(1); spi(0x06); spi_sel(0); }
static void sf_read(uint32_t a, uint8_t *p, uint32_t n) {
  spi_sel(1); sf_addr(0x13, a);
  for (uint32_t i = 0; i < n; i++) p[i] = spi(0);
  spi_sel(0);
}
static void sf_program(uint32_t a, const uint8_t *p, uint32_t n) {     // within one 256-byte page
  sf_wren(); spi_sel(1); sf_addr(0x12, a);
  for (uint32_t i = 0; i < n; i++) spi(p[i]);
  spi_sel(0); sf_wait();
}
static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
// The image last loaded over the serial line, into the flash: as the boot image (base 0: header in the first
// page, the image from SF_DATA; 'W'), or as it is at `base` (the kernel that executes in place, at SF_KERNEL:
// 0x6020_0000 as the processor sees it; 'K'). The two do not overlap: the boot image must end below SF_KERNEL.
#define SF_KERNEL  0x200000u
static void lcd_job(const char *what, const char *name);
static void lcd_progress(uint32_t done, uint32_t total);
static void lcd_result(int ok);
static int sflash_write(const uint8_t *img, uint32_t img_len, uint32_t base) {
  uint32_t at = base ? base : SF_DATA;
  if (!img_len) { puts_("  nothing loaded\n"); return 0; }
  if (!base && SF_DATA + img_len > SF_KERNEL) { puts_("  too long to go below the kernel: nothing written\n"); return 0; }
  if (at + (uint64_t)img_len > 0x2000000u) { puts_("  beyond the end of the flash: nothing written\n"); return 0; }
  if (sflash_id() != 0xef4019) { puts_("  not the flash this was written for: nothing written\n"); return 0; }
  uint32_t sum = 0, end = at + img_len;
  for (uint32_t i = 0; i < img_len; i++) sum += img[i];
  fj.total = img_len; fj.done = fj.written = 0;       // (the network loader asks how far this is; it is answered meanwhile)
  lcd_job("FLASH WRITE", base ? base == SF_KERNEL ? "kernel" : "image" : "boot image");
  puts_("  erasing "); putdec(((end + 0xffff) >> 16) - (base >> 16)); puts_(" blocks of 64 KiB");
  for (uint32_t a = base & ~0xffffu; a < end; a += 0x10000) {
    sf_wren(); spi_sel(1); sf_addr(0xdc, a); spi_sel(0); sf_wait(); putch('.'); eth_poll(); }
  puts_("\n  writing "); putdec(img_len); puts_(" bytes at 0x"); puthex(at, 8);
  for (uint32_t o = 0; o < img_len; o += 256) {
    sf_program(at + o, img + o, img_len - o < 256 ? img_len - o : 256);
    fj.done = fj.written = o;
    if ((o & 0xfff) == 0) eth_poll();
    if ((o & 0xffff) == 0) { putch('.'); lcd_progress(o, img_len); }
  }
  if (!base) {
    uint8_t h[12];
    for (int i = 0; i < 4; i++) { h[i] = SF_MAGIC >> (8 * i); h[4 + i] = img_len >> (8 * i); h[8 + i] = sum >> (8 * i); }
    sf_program(0, h, 12);                  // the header last: an interrupted write leaves no valid image
  }
  uint8_t b[256]; uint32_t back = 0;
  for (uint32_t o = 0; o < img_len; o += 256) {
    uint32_t n = img_len - o < 256 ? img_len - o : 256;
    sf_read(at + o, b, n);
    for (uint32_t i = 0; i < n; i++) back += b[i];
    if ((o & 0xfff) == 0) eth_poll();
  }
  fj.done = fj.written = img_len;
  lcd_progress(img_len, img_len); lcd_result(back == sum);
  puts_(back == sum ? "\n  read back: sum OK\n" : "\n  read back: SUM MISMATCH\n");
  return back == sum;
}
static void sflash_write_image(uint32_t base) { sflash_write((const uint8_t *)DDR_BASE, img_len, base); }
// The network loader's flash job (command 5): the bytes it put in memory, to the flash address it names; with bit 2
// of the flags, as the boot image (the header and the image, as 'W'). Not below the kernel otherwise.
static void flash_job(void) {
  fj.pending = 0;
  uint32_t off = fj.off; int bootimg = (fj.flags >> 2) & 1, ok = 0;
  if (fj.src < DDR_BASE || fj.src + fj.len > DDR_BASE + DDR_SIZE) puts_("  flash job: its bytes are not in memory\n");
  else if (!bootimg && (off < SF_KERNEL || (off & 0xffff))) puts_("  flash job: an address that is a multiple of 64 KiB, not below the kernel\n");
#ifndef SONATA_NO_FLASH_WRITE
  else ok = sflash_write((const uint8_t *)fj.src, fj.len, bootimg ? 0 : off);
#endif
  fj.state = ok ? 2 : 3;
}
// A file from the TFTP server straight to the flash, 64 KiB at a time: what has gathered at the start of memory is
// erased for (a block of the flash as the writing first reaches it), programmed, read back and compared, and only
// then is the server asked for more. So a file can be longer than the memory.
static struct { uint32_t pos, erased_to, limit, sum, len; } sk;
static int tf_sink(void) {
  uint8_t *buf = tf.dst, b[256];
  uint32_t n = tf.in_buf < 0x10000 ? tf.in_buf : 0x10000;
  if (sk.pos + (uint64_t)n > sk.limit) { puts_(" too long for its place in the flash"); return 1; }
  for (; sk.erased_to < sk.pos + n; sk.erased_to += 0x10000) { sf_wren(); spi_sel(1); sf_addr(0xdc, sk.erased_to); spi_sel(0); sf_wait(); }
  for (uint32_t o = 0; o < n; o += 256) sf_program(sk.pos + o, buf + o, n - o < 256 ? n - o : 256);
  eth_poll();                                           // (the loader asking how far this is)
  for (uint32_t o = 0; o < n; o += 256) {
    uint32_t c = n - o < 256 ? n - o : 256;
    sf_read(sk.pos + o, b, c);
    for (uint32_t i = 0; i < c; i++) { if (b[i] != buf[o + i]) { puts_(" the flash does not read back as written, at 0x"); puthex(sk.pos + o + i, 8); return 1; } sk.sum += b[i]; }
  }
  sk.pos += n; sk.len += n; fj.done = fj.written = sk.len; fj.total = tf.tsize;
  lcd_progress(sk.len, tf.tsize);
  for (uint32_t i = 0; i < tf.in_buf - n; i++) buf[i] = buf[n + i];
  tf.in_buf -= n;
  if (tf.in_buf && tf.last) return tf_sink();           // (the end, with more than 64 KiB gathered)
  putch('.');
  return 0;
}
// base 0 with bootimg: as the boot image (the image from SF_DATA, then the header: an interrupted write leaves none)
static int tftp_to_flash(const char *name, uint32_t base, int bootimg) {
  if (!bootimg && (base < SF_KERNEL || (base & 0xffff) || base >= 0x2000000u)) {
    puts_("  an address that is a multiple of 64 KiB, not below the kernel\n"); return 0; }
  if (sflash_id() != 0xef4019) { puts_("  not the flash this was written for: nothing written\n"); return 0; }
  if (!tftp_server()) return 0;
  sk.pos = bootimg ? SF_DATA : base; sk.erased_to = sk.pos & ~0xffffu; sk.sum = 0; sk.len = 0;
  sk.limit = bootimg ? SF_KERNEL : base < 0x800000u ? 0x800000u : 0x2000000u;   // boot image, kernel, the rest
  img_len = 0;                                          // (the memory's start is the buffer)
  { const char *b = name; for (const char *q = name; *q; q++) if (*q == '/') b = q + 1;
    lcd_job("FLASH UPDATE", b); }
  tf_want_sink = 1; int bad = tftp_get(name, DDR_BASE); tf_want_sink = 0;
  if (bad) { lcd_result(0); puts_("  NOT written whole\n"); return 0; }
  if (bootimg) {
    uint8_t h[12];
    for (int i = 0; i < 4; i++) { h[i] = SF_MAGIC >> (8 * i); h[4 + i] = sk.len >> (8 * i); h[8 + i] = sk.sum >> (8 * i); }
    sf_program(0, h, 12);
  }
  lcd_result(1);
  puts_("  in the flash at 0x"); puthex(bootimg ? 0 : base, 8); puts_(", read back and compared\n");
  return 1;
}
static void go_image(void);
static void net_job(void) {
  nj.pending = 0; loader_seen = 0;
  int ok;
  if (nj.flags & 2) {
    ok = tftp_server() && !tftp_get(nj.name, DDR_BASE);
    fj.state = ok ? 2 : 3;
    if (ok) { img_len = tf.got; for (uint64_t t0 = MTIME; MTIME - t0 < (uint64_t)CLOCK_HZ / 2; ) eth_poll(); go_image(); }   // (the host reads the result)
  } else if (nj.flags & 4) {           // the whole flash erased: as a new board has it (no image is started from it)
#ifdef SONATA_NO_FLASH_WRITE
    ok = 0;
#else
    ok = sflash_id() == 0xef4019;
    if (ok) {
      lcd_job("FLASH ERASE", "32 MiB");
      puts_("  erasing all 512 blocks of 64 KiB");
      for (uint32_t a = 0; a < 0x2000000u; a += 0x10000) {
        sf_wren(); spi_sel(1); sf_addr(0xdc, a); spi_sel(0); sf_wait();
        fj.done = fj.written = a + 0x10000; fj.total = 0x2000000u;
        if (!(a & 0xf0000)) { putch('.'); lcd_progress(a, 0x2000000u); }
        eth_poll();
      }
      uint8_t h[16]; sf_read(0, h, 16);
      for (int i = 0; i < 16; i++) ok &= h[i] == 0xff;
      lcd_progress(1, 1); lcd_result(ok); putch('\n');
    } else puts_("  not the flash this was written for: nothing erased\n");
#endif
    fj.state = ok ? 2 : 3;
  } else {
#ifdef SONATA_NO_FLASH_WRITE
    ok = 0;
#else
    ok = tftp_to_flash(nj.name, nj.off, nj.flags & 1);
#endif
    fj.state = ok ? 2 : 3;
  }
}
static int sflash_header(uint32_t *len, uint32_t *sum) {
  uint8_t h[12]; sf_read(0, h, 12);
  *len = le32(h + 4); *sum = le32(h + 8);
  return le32(h) == SF_MAGIC && *len != 0 && *len <= DDR_SIZE;
}
static int sflash_load_image(void) {
  uint32_t len, want, sum = 0;
  if (!sflash_header(&len, &want)) { puts_("  no boot image in the flash\n"); return 0; }
  uint8_t *img = (uint8_t *)DDR_BASE;
  uint64_t t0 = MTIME;
  sf_read(SF_DATA, img, len);
  for (uint32_t i = 0; i < len; i++) sum += img[i];
  puts_("  "); putdec(len); puts_(" bytes from the flash in "); putdec((MTIME - t0) / (CLOCK_HZ / 1000));
  puts_(sum == want ? " ms, sum OK\n" : " ms, SUM MISMATCH: not started\n");
  img_len = sum == want ? len : 0;
  return sum == want;
}
#endif

#ifdef SONATA
// ---------------------------------------------------------------- the board's Ethernet controller (KSZ8851SNL)
// Behind the SPI host of the earlier Sonata Linux design (spi_wb: registers at 0x4000_2000, the bytes to send in
// a buffer at +0x1000, those received at +0x1800), used here exactly as that design's BIOS used it. The chip's
// reset pin is bit 0 of 0x4000_004c (1 = held in reset); bit 1 there reads the chip's interrupt line (PLIC source
// 3). Linux drives the chip. The monitor pulses the reset once as it starts -- the chip can lose step with the
// SPI bus and then only its reset pin recovers it -- and 'e' shows that the chip is there and answers: reset,
// chip ID (register 0xC0: 0x887x), a register written and read back, the interrupt line. Nothing is left enabled.
#define ETH_SPI(o) REG32(0x40002000 + (o))
#define ETH_PINS   REG32(0x4000004c)
#ifndef NET_LINK_MS
#define NET_LINK_MS 3000                   /* how long the link is waited for before the flash is started from */
#endif
#ifndef ETH_RESET_MS
#define ETH_RESET_MS 20                    /* held in reset; five times as long before the chip is spoken to */
#endif
enum { ESPI_CFG = 0x0c, ESPI_CONTROL = 0x10, ESPI_STATUS = 0x14, ESPI_START = 0x18, ESPI_CS = 0x28, ESPI_TX = 0x1000, ESPI_RX = 0x1800 };
static void wait_ms(unsigned ms) { for (uint64_t t0 = MTIME; MTIME - t0 < (uint64_t)(CLOCK_HZ / 1000) * ms; ) ; }
static void eth_reset(void) { ETH_PINS = 1; wait_ms(ETH_RESET_MS); ETH_PINS = 0; }
static uint32_t eth_xfer4(uint32_t tx) {              // four bytes within one chip select, the first in bits 7:0
  ETH_SPI(ESPI_TX) = tx;
  ETH_SPI(ESPI_CS) = 0; ETH_SPI(ESPI_START) = 4;
  for (int n = 100000; !(ETH_SPI(ESPI_STATUS) & (1u << 26)) && n; n--) ;
  ETH_SPI(ESPI_CS) = 1;
  return ETH_SPI(ESPI_RX);
}
static uint32_t eth_op(int wr, uint8_t reg) {         // a 16-bit register: two of the four byte enables of its word
  return ((wr ? 0x40 : 0x00) | ((reg & 2 ? 0xc : 0x3) << 2) | (reg >> 6)) | (((reg << 2) & 0xf0) << 8);
}
static uint16_t eth_rd(uint8_t reg) { return eth_xfer4(eth_op(0, reg)) >> 16; }
static void eth_wr(uint8_t reg, uint16_t v) { eth_xfer4(eth_op(1, reg) | (uint32_t)v << 16); }
static void eth_check(void) {
  eth_reset(); wait_ms(5 * ETH_RESET_MS);
  ETH_SPI(ESPI_CONTROL) = 1u << 31; wait_ms(1);       // as the BIOS: the host reset, most significant bit first,
  ETH_SPI(ESPI_CFG) = (1u << 29) | 1; ETH_SPI(ESPI_CS) = 1;   // mode 0, clk / 4; the chip select pulsed
  for (int i = 0; i < 10; i++) { ETH_SPI(ESPI_CS) = 0; ETH_SPI(ESPI_CS) = 1; }
  uint16_t id = eth_rd(0xc0);
  puts_("  chip ID "); puthex(id, 4); puts_((id & 0xfff0) == 0x8870 ? " (KSZ8851)\n" : " (NOT a KSZ8851)\n");
  uint16_t mac = eth_rd(0x10);
  eth_wr(0x10, 0x5aa5); uint16_t b1 = eth_rd(0x10); eth_wr(0x10, 0xa55a); uint16_t b2 = eth_rd(0x10); eth_wr(0x10, mac);
  puts_("  MARL "); puthex(mac, 4); puts_(", written 5aa5 a55a, read "); puthex(b1, 4); putch(' '); puthex(b2, 4); putch('\n');
  int i0 = (ETH_PINS >> 1) & 1;
  eth_wr(0x90, 0x8000);                               // interrupt on a change of link only
  uint16_t isr = eth_rd(0x92); int i1 = (ETH_PINS >> 1) & 1;
  eth_wr(0x90, 0); eth_wr(0x92, 0xffff); int i2 = (ETH_PINS >> 1) & 1;
  puts_("  ISR "); puthex(isr, 4); puts_(", interrupt line: masked "); putdec(i0); puts_(", link change enabled "); putdec(i1);
  puts_(", cleared "); putdec(i2); puts_("; P1SR "); puthex(eth_rd(0xf8), 4); putch('\n');
  int ok = (id & 0xfff0) == 0x8870 && b1 == 0x5aa5 && b2 == 0xa55a && !i0 && !i2 && i1 == (isr >> 15);
  puts_(ok ? "  Ethernet controller: OK\n" : "  Ethernet controller: FAILED\n");
}
// The monitor's own use of the controller: the set-up, the sending and the receiving of fpga/sw/ethtest.c, which is
// the earlier design's BIOS's. Polled; the chip's interrupt line is not used. Before anything is started the chip
// is reset by its pin again (eth_stop), so Linux finds it as it always did.
enum { K_MARL = 0x10, K_MARM = 0x12, K_MARH = 0x14, K_GRR = 0x26, K_TXCR = 0x70, K_RXCR1 = 0x74, K_RXCR2 = 0x76, K_TXMIR = 0x78,
       K_RXFHSR = 0x7c, K_RXFHBCR = 0x7e, K_TXQCR = 0x80, K_RXQCR = 0x82, K_TXFDPR = 0x84, K_RXFDPR = 0x86, K_IER = 0x90, K_ISR = 0x92,
       K_RXFCTR = 0x9c, K_FCLWR = 0xb0, K_FCHWR = 0xb2, K_CIDER = 0xc0, K_P1CR = 0xf6, K_P1SR = 0xf8, K_RXQ = 1 << 5 };
static void eth_set(uint8_t reg, uint16_t m) { eth_wr(reg, eth_rd(reg) | m); }
static void eth_idle(void) { for (int n = 100000; !(ETH_SPI(ESPI_STATUS) & (1u << 26)) && n; n--) ; }
static int eth_link(void) { return net_up && ((eth_rd(K_P1SR) >> 5) & 1); }
static void eth_stop(void) { if (net_up) eth_reset(); net_up = 0; }
static void eth_init(void) {
  uint16_t id = 0;
  net_up = 0;
  eth_reset(); wait_ms(5 * ETH_RESET_MS);
  for (int attempt = 0; attempt < 3 && (id & 0xfff0) != 0x8870; attempt++) {
    ETH_SPI(ESPI_CONTROL) = 1u << 31; wait_ms(1);
    ETH_SPI(ESPI_CFG) = (1u << 29) | 1; ETH_SPI(ESPI_CS) = 1; eth_idle(); wait_ms(1);
    for (int i = 0; i < 10; i++) { ETH_SPI(ESPI_CS) = 0; wait_ms(1); ETH_SPI(ESPI_CS) = 1; wait_ms(1); }
    wait_ms(ETH_RESET_MS / 2);
    eth_wr(K_GRR, 1); wait_ms(5 * ETH_RESET_MS); eth_wr(K_GRR, 0); wait_ms(5 * ETH_RESET_MS);
    id = eth_rd(K_CIDER);
  }
  if ((id & 0xfff0) != 0x8870) { puts_("  the Ethernet controller does not answer: no network\n"); return; }
  eth_wr(K_MARH, my_mac[0] << 8 | my_mac[1]); eth_wr(K_MARM, my_mac[2] << 8 | my_mac[3]); eth_wr(K_MARL, my_mac[4] << 8 | my_mac[5]);
  eth_wr(K_TXFDPR, 0x4000); eth_wr(K_TXCR, 0x00ee);
  eth_wr(K_RXFDPR, 0x4000); eth_wr(K_RXFCTR, 0x0001); eth_wr(K_RXCR1, 0x7ce0); eth_wr(K_RXCR2, 0x009c); eth_wr(K_RXQCR, K_RXQ);
  eth_set(K_P1CR, 1 << 13);                              // auto-negotiation again
  eth_wr(K_FCLWR, 0x0600); eth_wr(K_FCHWR, 0x0400);
  eth_wr(K_ISR, 0xffff); eth_wr(K_IER, 0xe000);
  eth_set(K_TXCR, 1); eth_set(K_RXCR1, 1);
  net_up = 1;
}
// send the frame built in TX_BUF
static void eth_send(int len) {
  if (!net_up) return;
  int t = 100000;
  while (t-- > 0 && (eth_rd(K_TXMIR) & 0x0fff) < len + 4) ;
  if (t <= 0) return;
  eth_wr(K_TXFDPR, 0x4000);
  eth_wr(K_RXQCR, K_RXQ | (1 << 3));                     // the chip's data transfer mode
  uint32_t pad = (-len) & 3, total = 1 + 4 + len + pad;
  net_tx[0] = 0xc0; net_tx[1] = 0x00; net_tx[2] = 0x80; net_tx[3] = len & 255; net_tx[4] = len >> 8;
  for (uint32_t i = 0; i < pad + 3; i++) net_tx[5 + len + i] = 0;
  for (uint32_t i = 0; i < total; i += 4)
    ETH_SPI(ESPI_TX + i) = net_tx[i] | net_tx[i + 1] << 8 | net_tx[i + 2] << 16 | (uint32_t)net_tx[i + 3] << 24;
  ETH_SPI(ESPI_CS) = 0; ETH_SPI(ESPI_START) = total; eth_idle(); ETH_SPI(ESPI_CS) = 1;
  eth_wr(K_RXQCR, K_RXQ);
  eth_set(K_TXQCR, 1);                                   // into the queue
  n_tx++;
}
static void eth_poll(void) {
  if (!net_up) return;
  uint16_t isr = eth_rd(K_ISR);
  if (isr) eth_wr(K_ISR, isr);
  if (isr & (1 << 8)) { uint16_t c = eth_rd(K_RXCR1); if (!(c & 1)) eth_wr(K_RXCR1, c | 1); }
  if (!(isr & (1 << 13))) return;
  uint16_t frames = eth_rd(K_RXFCTR) >> 8;
  for (uint16_t f = 0; f < frames; f++) {
    uint16_t st = eth_rd(K_RXFHSR), len = eth_rd(K_RXFHBCR) & 0xfff;
    if (!(st & 0x8000) || (st & 0x17) || len <= 4 || len > 1536) { eth_wr(K_RXQCR, K_RXQ | 1); continue; }   // let go of it
    uint16_t flen = len - 4, al = (len + 3) & ~3;
    eth_wr(K_RXFDPR, 0x4000);
    eth_wr(K_RXQCR, K_RXQ | (1 << 3));
    uint32_t total = 1 + al + 8;
    ETH_SPI(ESPI_TX) = 0x80;
    for (uint32_t w = 1; w < (total + 3) / 4; w++) ETH_SPI(ESPI_TX + 4 * w) = 0;
    ETH_SPI(ESPI_CS) = 0; ETH_SPI(ESPI_START) = total; eth_idle();
    for (uint32_t w = 2; w <= (9 + flen) / 4; w++) {     // the frame begins nine bytes in: byte 1 of word 2
      uint32_t v = ETH_SPI(ESPI_RX + 4 * w);
      for (int k = 0; k < 4; k++) { int i = 4 * (int)w + k - 9; if (i >= 0 && i < flen) net_rx[i] = v >> (8 * k); }
    }
    ETH_SPI(ESPI_CS) = 1;
    eth_wr(K_RXQCR, K_RXQ | 1);
    if (!__builtin_memcmp(net_rx + 6, my_mac, 6)) continue;      // our own
    eth_rx(net_rx, flen);
  }
}
#endif

#ifdef SONATA
// ---------------------------------------------------------------- the board's LCD
// The hardware (legend_lcdfb.sv) initialises the panel and sends it the frame buffer for ever; the frame buffer
// is memory. lcd_check() writes and reads it in every access size; lcd_screen() draws what is to be seen after
// reset: a white line round the edge of the panel, the name and the build, eight colour bars (white, yellow,
// cyan, green, magenta, red, blue, black), a ramp of each of red, green and blue from dark at the left, the
// three names in their colours. Each part is written with a different access size (8, 16, 32, 64 bits), so the
// picture also shows that all of them arrive. scripts/lcd_expect.py makes the same picture for the simulation.
#include "font8x8.h"
#define REG16(a) (*(volatile uint16_t *)(a))
#define LCD_W 160
#define LCD_H 128
#define LCD16(x, y) REG16(LCD_FB + 2 * ((y) * LCD_W + (x)))
static int lcd_check(void) {
  int ok = 1;
  for (int k = 0; k < 2; k++) {
    uint64_t a = LCD_FB + (k ? 0x9ff8 : 0x2008), old = REG64(a);
    REG64(a) = 0x8877665544332211UL;
    for (int i = 0; i < 8; i++) ok &= REG8(a + i) == 0x11 * (i + 1);
    for (int i = 0; i < 4; i++) ok &= REG16(a + 2 * i) == 0x2211 + 0x2222 * i;
    ok &= REG32(a) == 0x44332211 && REG32(a + 4) == 0x88776655;
    REG8(a + 2) = 0xa5; REG16(a + 4) = 0xc3d2;
    ok &= REG64(a) == 0x8877c3d244a52211UL;
    REG32(a + 4) = 0x0badcafe; REG8(a + 7) = 0x5a; REG16(a) = 0x1234;
    ok &= REG64(a) == 0x5aadcafe44a51234UL;
    REG64(a) = old;
    ok &= REG64(a) == old;
  }
  return ok;
}
static void lcd_text(int x, int y, const char *s, uint16_t fg) {
  for (; *s; s++, x += 8)
    for (int r = 0; r < 8; r++)
      for (int c = 0; c < 8; c++) LCD16(x + c, y + r) = (font8x8[(*s - 32) & 127][r] >> c & 1) ? fg : 0;
}
// A flash write on the LCD: what it is, a bar from 0 to 100 % and the figure; then how it ended.
static void lcd_job(const char *what, const char *name) {
  char n[20]; int i = 0;
  for (int k = 0; k < LCD_W * LCD_H / 4; k++) REG64(LCD_FB + 8 * k) = 0;
  for (; i < 19 && name[i]; i++) n[i] = name[i];
  n[i] = 0;
  lcd_text(4, 8, what, 0xffe0); lcd_text(4, 24, n, 0x07ff);
  for (int x = 3; x < 157; x++) { LCD16(x, 51) = 0xffff; LCD16(x, 68) = 0xffff; }
  for (int y = 51; y <= 68; y++) { LCD16(3, y) = 0xffff; LCD16(156, y) = 0xffff; }
  lcd_progress(0, 0);
}
static void lcd_progress(uint32_t done, uint32_t total) {
  char t[12]; int i = 0;
  uint32_t v = total ? (uint32_t)((uint64_t)done * 100 / total) : done >> 10;   // per cent, or KiB if the length is not known
  if (total && v > 100) v = 100;
  uint32_t w = total ? 150 * v / 100 : 0;
  for (uint32_t x = 0; x < 150; x++) { uint16_t c = x < w ? 0x07e0 : 0; for (int y = 54; y <= 65; y++) LCD16(5 + x, y) = c; }
  char d[8]; int k = 0;
  do d[k++] = '0' + v % 10; while (v /= 10);
  while (k) t[i++] = d[--k];
  if (total) t[i++] = '%'; else { t[i++] = ' '; t[i++] = 'K'; t[i++] = 'B'; }
  while (i < 9) t[i++] = ' ';
  t[i] = 0;
  lcd_text(4, 78, t, 0xffff);
}
static void lcd_result(int ok) { lcd_text(4, 100, ok ? "DONE, verified    " : "FAILED            ", ok ? 0x07e0 : 0xf800); }
static void lcd_screen(void) {
  static const uint16_t bar[8] = { 0xffff, 0xffe0, 0x07ff, 0x07e0, 0xf81f, 0xf800, 0x001f, 0x0000 };
  char b[15] = "build ";
  for (int i = 0; i < LCD_W * LCD_H / 4; i++) REG64(LCD_FB + 8 * i) = 0;
  lcd_text(4, 3, "legend64 on " BOARD, 0xffff);
  for (int i = 0; i < 8; i++) b[6 + i] = "0123456789abcdef"[BUILD_ID >> (28 - 4 * i) & 15];
  b[14] = 0;
  lcd_text(4, 13, b, 0x07ff);
  for (int y = 24; y < 72; y++)                                   // the bars: 64-bit writes
    for (int i = 0; i < LCD_W / 4; i++) REG64(LCD_FB + 2 * (y * LCD_W + 4 * i)) = bar[i / 5] * 0x0001000100010001UL;
  for (int y = 74; y < 98; y++)                                   // the ramps: 32-bit writes
    for (int x = 0; x < LCD_W; x += 2) {
      uint32_t p0 = y < 82 ? (x / 5) << 11 : y < 90 ? (x * 2 / 5) << 5 : x / 5;
      uint32_t p1 = y < 82 ? ((x + 1) / 5) << 11 : y < 90 ? ((x + 1) * 2 / 5) << 5 : (x + 1) / 5;
      REG32(LCD_FB + 2 * (y * LCD_W + x)) = p0 | p1 << 16;
    }
  lcd_text(4, 101, "RED", 0xf800); lcd_text(36, 101, "GREEN", 0x07e0); lcd_text(84, 101, "BLUE", 0x001f);
  lcd_text(4, 112, "160x128 RGB565", 0xffff);
  for (int i = 0; i < 2 * LCD_W; i++) { REG8(LCD_FB + i) = 0xff; REG8(LCD_FB + 2 * (LCD_H - 1) * LCD_W + i) = 0xff; }   // bytes
  for (int y = 0; y < LCD_H; y++)
    for (int i = 0; i < 2; i++) { REG8(LCD_FB + 2 * y * LCD_W + i) = 0xff; REG8(LCD_FB + 2 * (y * LCD_W + LCD_W - 1) + i) = 0xff; }
}
#include "sdcard.h"                // the microSD slot: 'c' (and, in the simulation's monitor, 'C')
#endif

int main(void) {
  LEDS = 1;
#ifdef SONATA
  lcd_ok = lcd_check();
  lcd_screen();
  eth_init();                       // (the link negotiates while the memory is tested)
#endif
  puts_("\n\nlegend64 on " BOARD " - RV64GC boot monitor\n");
  int ddr_bad = 0;
  (void)ddr_bad;
#if !defined(QUICK) && !defined(NO_DDR_SOFT)
  if (STATUS & ST_DDR_SOFT) {
    ddr_bad = !sdram_init();
    puts_(ddr_bad ? "DDR3 INITIALISATION FAILED\n" : "DDR3 ready\n");
  }
#endif
#ifndef NO_NET
  eth_init();
#endif
  status();
#ifndef NO_FLASH
  flash_id();
#endif
#ifndef QUICK
  puts_("memory test:\n");
  int bad = ddr_bad | memtest();
  puts_("floating point:\n");
  bad |= fpcheck();
  LEDS = bad ? 0x1f : 3;
  selftest_failed = bad;
  puts_(bad ? "SELF-TEST FAILED\n" : "self-test passed\n");
#endif
#ifndef NO_NET
  arp_send(0, 0, my_ip);   // gratuitous ARP announces the address
#endif
#if (!defined(QUICK) || defined(AUTOBOOT)) && !defined(NO_NET)
  if (!selftest_failed) {
    puts_("booting from the network in 3 s; any key for the prompt\n");
    if (wait_for(0, 3000) == 1) tftp_boot();
  }
#endif
#ifdef SONATA
  { uint32_t len, sum;
#ifndef QUICK
    for (uint64_t t0 = MTIME; net_up && !eth_link() && MTIME - t0 < (uint64_t)(CLOCK_HZ / 1000) * NET_LINK_MS; ) wait_ms(NET_LINK_MS / 60);
#endif
    if (eth_link()) { arp_send(0, 0, my_ip); puts_("  network: 192.168.1.240, the loader's port 6464\n"); }   // announces the address
    else puts_("  network: no link\n");
    sflash_quad_init();
    if (sflash_header(&len, &sum)) {
      puts_("boot image in the flash: starting in 2 s; any key, or the network loader, for the prompt\n");
      uint64_t t0 = MTIME; int key = 0;
#ifndef QUICK
      while (MTIME - t0 < 2 * (uint64_t)CLOCK_HZ) { eth_poll(); if (loader_seen || getch_nb() >= 0) { key = 1; break; } }
#else
      (void)t0;                           // (a build for simulation does not wait)
#endif
      if (!key && sflash_load_image()) go_image();
    }
  }
#endif
  puts_("> ");
  for (;;) {
#ifndef NO_NET
    eth_poll();
    if (boot_entry) boot(boot_entry, boot_arg);
    if (fj.pending) { putch('\n'); flash_job(); puts_("> "); }
#endif
#ifdef SONATA
    eth_poll();
    if (net_go) { net_go = 0; putch('\n'); go_image(); puts_("> "); }
    if (boot_entry) boot(boot_entry, boot_arg);
    if (fj.pending) { putch('\n'); flash_job(); puts_("> "); }
    if (nj.pending) { putch('\n'); net_job(); puts_("> "); }
#endif
    int c = getch_nb();
    if (c < 0) continue;
    if (c == 'i') { putch('\n'); status(); }
    else if (c == 'm') { putch('\n'); memtest(); }
#if !defined(QUICK) && !defined(NO_DDR_SOFT)
    else if (c == 'd' && (STATUS & ST_DDR_SOFT)) { putch('\n'); eth_stop(); sdram_init(); eth_init(); }
#endif
    else if (c == 'f') { putch('\n'); fpcheck(); }
#ifndef NO_NET
    else if (c == 'b') { putch('\n'); loader_seen = 0; tftp_boot(); }
    else if (c == 'U') { putch('\n'); loader_seen = 0; tftp_flash(); }
#endif
#ifndef NO_FLASH
    else if (c == 'F') { putch('\n'); flash_id(); }
    else if (c == 'R') { putch('\n'); reconfigure(); }
#endif
    else if (c == 'L') serial_load();
    else if (c == 'g') go_image();
#ifdef SONATA
    else if (c == 'F') { putch('\n'); sflash_id(); }
    else if (c == 'e') { putch('\n'); eth_check(); eth_init(); }
    else if (c == 'n') {                 // the boot image from the TFTP server, started as 'g' would
      putch('\n'); loader_seen = 0;
      if (tftp_server() && !tftp_get("legend64/sonata-boot.img", DDR_BASE)) { img_len = tf.got; go_image(); }
    }
    else if (c == 'c') { putch('\n'); sd_report(); }                       // the microSD slot: reads only
#ifdef SD_WRITE_TEST
    else if (c == 'C') { putch('\n'); sd_write_test(); }
#endif
    else if (c == 'l') { putch('\n'); lcd_ok = lcd_check(); lcd_screen(); LCD_REG = 0; status(); }   // the LCD's picture again
    else if (c == 'P') { putch('\n'); LCD_REG ^= 2; status(); }                                    // the hardware's test pattern, on and off
#ifndef SONATA_NO_FLASH_WRITE           /* a monitor for trying things on a board whose flash must stay as it is */
    else if (c == 'Q') {                 // set the flash's QE bit (it keeps it): write enable, write status register 2
      putch('\n');
      if (sflash_id() != 0xef4019) puts_("  not the flash this was written for: nothing written\n");
      else if (sf_qe()) puts_("  QE is already set\n");
      else { sf_wren(); spi_sel(1); spi(0x31); spi(0x02); spi_sel(0); sf_wait(); puts_(sf_qe() ? "  QE set\n" : "  QE did not set\n"); }
      sflash_quad_init();
    }
    else if (c == 'W') { putch('\n'); sflash_write_image(0); }
    else if (c == 'K') { putch('\n'); sflash_write_image(SF_KERNEL); }
    else if (c == 'A') {                 // 'A' and eight hex digits: the loaded image as it is at that flash address
      uint32_t at = 0; int ok = 1;       // (the root filesystem goes in in pieces: it is larger than the memory)
      for (int i = 0; i < 8; i++) {
        uint8_t h = getch();
        int v = h >= '0' && h <= '9' ? h - '0' : h >= 'a' && h <= 'f' ? h - 'a' + 10 : -1;
        if (v < 0) ok = 0;
        at = at << 4 | (v & 15);
      }
      putch('\n');
      if (ok && at >= SF_KERNEL && !(at & 0xffff)) sflash_write_image(at);
      else puts_("  an address of eight hex digits, a multiple of 64 KiB, not below the kernel\n");
    }
#endif
#ifndef SONATA_NO_FLASH_WRITE
    else if (c == 'U') {                 // the whole system from the TFTP server to the flash; the boot image last
      putch('\n'); loader_seen = 0;
      if (tftp_to_flash("legend64/sonata-kernel.img", SF_KERNEL, 0) && tftp_to_flash("legend64/sonata-root.img", 0x800000, 0))
        tftp_to_flash("legend64/sonata-boot.img", 0, 1);
    }
#endif
    else if (c == 'b') { putch('\n'); if (sflash_load_image()) go_image(); }
#endif
    else continue;
    puts_("> ");
  }
}
