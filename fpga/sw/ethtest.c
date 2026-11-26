// SPDX-License-Identifier: Apache-2.0
// ethtest: the Sonata's Ethernet controller (KSZ8851SNL) without Linux -- a program for the monitor's serial
// loader ('L', then 'g'; runs at 0x8000_0000 in machine mode). It drives the chip through the SPI host exactly
// as the earlier Sonata design's BIOS did (spieth_boot.c: the same register values and sequences): reset, chip
// ID, initialisation, then it waits for the link, asks for the workstation's address by ARP once a second until
// it is answered, and answers ARP and ping for its own address, printing what it sees. It separates the
// hardware (SPI host, pins, chip, cable) from the Linux driver.
//   make sonata-ethtest  ->  ethtest.bin;  -DMY_IP=... -DPEER_IP=... (host order) choose the addresses
#include <stdint.h>
#define REG32(a)   (*(volatile uint32_t *)(a))
#define REG8(a)    (*(volatile uint8_t *)(a))
#define MTIME      (*(volatile uint64_t *)0x0200bff8UL)
#define CLOCK_HZ   REG32(0x2000000c)
#define SPI(o)     REG32(0x40002000 + (o))
#define SPI_TX     ((volatile uint32_t *)0x40003000)
#define SPI_RX     ((volatile uint32_t *)0x40003800)
#define ETH_PINS   REG32(0x4000004c)
enum { S_CFG = 0x0c, S_CONTROL = 0x10, S_STATUS = 0x14, S_START = 0x18, S_CS = 0x28 };
enum { MARL = 0x10, MARM = 0x12, MARH = 0x14, GRR = 0x26, TXCR = 0x70, TXSR = 0x72, RXCR1 = 0x74, RXCR2 = 0x76, TXMIR = 0x78,
       RXFHSR = 0x7c, RXFHBCR = 0x7e, TXQCR = 0x80, RXQCR = 0x82, TXFDPR = 0x84, RXFDPR = 0x86, IER = 0x90, ISR = 0x92,
       RXFCTR = 0x9c, FCLWR = 0xb0, FCHWR = 0xb2, CIDER = 0xc0, PMECR = 0xd4, P1MBCR = 0xe4, P1MBSR = 0xe6, P1CR = 0xf6, P1SR = 0xf8 };
#define IPA(a, b, c, d) (((uint32_t)(a) << 24) | ((b) << 16) | ((c) << 8) | (d))
#ifndef MY_IP
#define MY_IP   IPA(192, 168, 1, 240)
#endif
#ifndef PEER_IP
#define PEER_IP IPA(192, 168, 1, 176)
#endif
static const uint8_t my_mac[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01};

__asm__(".section .text.init,\"ax\"\n.global _start\n_start:\n"
        ".option push\n.option norelax\nla gp, __global_pointer$\n.option pop\n"
        "la sp, _stack_top\nla t0, _start\ncsrw mtvec, t0\ncall main\n1: j 1b\n.text\n");

static void putch(int c) { if (c == '\n') putch('\r'); while (!(REG8(0x10000005) & 0x20)) ; REG8(0x10000000) = c; }
static void puts_(const char *s) { while (*s) putch(*s++); }
static void hex(uint32_t v, int n) { for (int i = n - 1; i >= 0; i--) putch("0123456789abcdef"[(v >> (4 * i)) & 15]); }
static void dec(uint32_t v) { char b[11]; int i = 0; do b[i++] = '0' + v % 10; while (v /= 10); while (i) putch(b[--i]); }
static void ip(uint32_t a) { dec(a >> 24); putch('.'); dec((a >> 16) & 255); putch('.'); dec((a >> 8) & 255); putch('.'); dec(a & 255); }
static void mac(const uint8_t *m) { for (int i = 0; i < 6; i++) { if (i) putch(':'); hex(m[i], 2); } }
static uint64_t ms_now(void) { return MTIME / (CLOCK_HZ / 1000); }
static void delay_ms(uint32_t ms) { for (uint64_t t0 = MTIME; MTIME - t0 < (uint64_t)(CLOCK_HZ / 1000) * ms; ) ; }
static void cpy(uint8_t *d, const uint8_t *s, int n) { while (n--) *d++ = *s++; }
static void put32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static uint32_t get32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

// ---- the SPI host, as the BIOS used it
static int spi_timeouts;
static void spi_wait_idle(void) { for (int n = 100000; !(SPI(S_STATUS) & (1u << 26)); ) if (--n <= 0) { spi_timeouts++; return; } }
static void spi_xfer(uint32_t len) { SPI(S_CS) = 0; SPI(S_START) = len; spi_wait_idle(); SPI(S_CS) = 1; }
static uint32_t op(int wr, uint8_t reg) { return ((wr ? 0x40 : 0) | ((reg & 2 ? 0xc : 0x3) << 2) | (reg >> 6)) | (((reg << 2) & 0xf0) << 8); }
static uint16_t rd(uint8_t reg) { SPI_TX[0] = op(0, reg); spi_xfer(4); return SPI_RX[0] >> 16; }
static void wr(uint8_t reg, uint16_t v) { SPI_TX[0] = op(1, reg) | (uint32_t)v << 16; spi_xfer(4); }
static void set(uint8_t reg, uint16_t m) { wr(reg, rd(reg) | m); }
static void preg(const char *n, uint8_t reg) { puts_(n); putch('='); hex(rd(reg), 4); putch(' '); }

static const uint16_t rc_rxqcr = 1 << 5;                 // RXFCTE
static uint32_t n_tx, n_rx, n_bad, n_arp_rq, n_arp_rp, n_ping, n_own;
static uint8_t txb[1600], rxb[1600];
static void tx_frame(const uint8_t *buf, uint16_t len) {
  int t = 100000;
  while (t-- > 0 && (rd(TXMIR) & 0x0fff) < len + 4) ;
  if (t <= 0) { puts_("TX FIFO full\n"); return; }
  wr(TXFDPR, 0x4000);
  wr(RXQCR, rc_rxqcr | (1 << 3));                        // start DMA
  uint32_t pad = (-len) & 3, total = 1 + 4 + len + pad;
  txb[0] = 0xc0; txb[1] = 0x00; txb[2] = 0x80; txb[3] = len & 255; txb[4] = len >> 8;
  if (buf != txb + 5) cpy(txb + 5, buf, len);
  for (uint32_t i = 0; i < pad; i++) txb[5 + len + i] = 0;
  for (uint32_t i = 0; i < total; i += 4) SPI_TX[i / 4] = txb[i] | txb[i + 1] << 8 | txb[i + 2] << 16 | (uint32_t)txb[i + 3] << 24;
  SPI(S_CS) = 0; SPI(S_START) = total; spi_wait_idle(); SPI(S_CS) = 1;
  wr(RXQCR, rc_rxqcr);
  set(TXQCR, 1);                                         // enqueue
  n_tx++;
}
static uint16_t csum(const uint8_t *p, int len) {
  uint32_t s = 0;
  for (; len > 1; p += 2, len -= 2) s += p[0] << 8 | p[1];
  if (len) s += p[0] << 8;
  while (s >> 16) s = (s & 0xffff) + (s >> 16);
  return ~s;
}
static void arp(int reply, const uint8_t *tmac, uint32_t tip) {
  uint8_t *p = txb + 5;
  for (int i = 0; i < 6; i++) p[i] = reply ? tmac[i] : 0xff;
  cpy(p + 6, my_mac, 6); p[12] = 0x08; p[13] = 0x06;
  p[14] = 0; p[15] = 1; p[16] = 8; p[17] = 0; p[18] = 6; p[19] = 4; p[20] = 0; p[21] = reply ? 2 : 1;
  cpy(p + 22, my_mac, 6); put32(p + 28, MY_IP);
  for (int i = 0; i < 6; i++) p[32 + i] = reply ? tmac[i] : 0;
  put32(p + 38, tip);
  tx_frame(p, 42);
}
static int peer_known;
static void rx_poll(int verbose) {
  uint16_t isr = rd(ISR);
  if (isr) wr(ISR, isr);
  if (isr & (1 << 8)) { uint16_t c = rd(RXCR1); if (!(c & 1)) wr(RXCR1, c | 1); }
  if (!(isr & (1 << 13))) return;
  uint16_t frames = rd(RXFCTR) >> 8;
  for (uint16_t f = 0; f < frames; f++) {
    uint16_t st = rd(RXFHSR), len = rd(RXFHBCR) & 0xfff;
    if (!(st & 0x8000) || (st & 0x17) || len <= 4 || len > 1536) {
      n_bad++; if (verbose) { puts_("  bad frame: status "); hex(st, 4); puts_(" length "); dec(len); putch('\n'); }
      wr(RXQCR, rc_rxqcr | 1); continue;
    }
    uint16_t flen = len - 4, al = (len + 3) & ~3;
    wr(RXFDPR, 0x4000);
    wr(RXQCR, rc_rxqcr | (1 << 3));
    uint32_t total = 1 + al + 8;
    SPI_TX[0] = 0x80;
    for (uint32_t w = 1; w < (total + 3) / 4; w++) SPI_TX[w] = 0;
    SPI(S_CS) = 0; SPI(S_START) = total; spi_wait_idle();
    for (uint32_t i = 0; i < flen; i++) rxb[i] = SPI_RX[(9 + i) / 4] >> (8 * ((9 + i) & 3));
    SPI(S_CS) = 1;
    wr(RXQCR, rc_rxqcr | 1);
    if (!__builtin_memcmp(rxb + 6, my_mac, 6)) { n_own++; continue; }
    n_rx++;
    uint16_t et = rxb[12] << 8 | rxb[13];
    uint8_t *p = rxb + 14;
    if (verbose && n_rx <= 12) {
      puts_("  rx "); dec(flen); puts_(" bytes from "); mac(rxb + 6); puts_(" to "); mac(rxb); puts_(" type "); hex(et, 4); putch('\n');
    }
    if (et == 0x0806 && flen >= 42) {
      uint16_t o = p[6] << 8 | p[7];
      if (o == 1 && get32(p + 24) == MY_IP) {
        n_arp_rq++; puts_("  ARP: who has "); ip(MY_IP); puts_("? asked by "); ip(get32(p + 14)); puts_(" -> answered\n");
        uint8_t m[6]; cpy(m, p + 8, 6); arp(1, m, get32(p + 14));
      } else if (o == 2 && get32(p + 14) == PEER_IP) {
        n_arp_rp++;
        if (!peer_known) { puts_("  ARP REPLY: "); ip(PEER_IP); puts_(" is at "); mac(p + 8); putch('\n'); }
        peer_known = 1;
      }
    } else if (et == 0x0800 && p[9] == 1 && get32(p + 16) == MY_IP && p[20] == 8) {
      uint16_t tot = p[2] << 8 | p[3], il = tot - 20;
      if (tot + 14 > flen || tot < 28) continue;
      uint8_t *q = txb + 5;
      cpy(q, rxb + 6, 6); cpy(q + 6, my_mac, 6); q[12] = 8; q[13] = 0;
      uint8_t *h = q + 14;
      h[0] = 0x45; h[1] = 0; h[2] = tot >> 8; h[3] = tot; h[4] = h[5] = h[6] = h[7] = 0; h[8] = 64; h[9] = 1; h[10] = h[11] = 0;
      put32(h + 12, MY_IP); cpy(h + 16, p + 12, 4);
      uint16_t c = csum(h, 20); h[10] = c >> 8; h[11] = c;
      uint8_t *ic = h + 20; cpy(ic, p + 20, il); ic[0] = 0; ic[2] = ic[3] = 0;
      c = csum(ic, il); ic[2] = c >> 8; ic[3] = c;
      tx_frame(q, 14 + tot);
      if (++n_ping <= 5) { puts_("  ping from "); ip(get32(p + 12)); puts_(" -> answered\n"); }
    }
  }
}

int main(void) {
  puts_("\nethtest: KSZ8851 on the SPI host, as the earlier design's BIOS drove it; I am "); ip(MY_IP); puts_(" ("); mac(my_mac);
  puts_("), the peer "); ip(PEER_IP); putch('\n');
  ETH_PINS = 1; delay_ms(20); ETH_PINS = 0; delay_ms(100);       // the reset pin
  uint16_t id = 0;
  for (int attempt = 0; attempt < 3; attempt++) {
    SPI(S_CONTROL) = 1u << 31; delay_ms(1);
    SPI(S_CFG) = (1u << 29) | 1; SPI(S_CS) = 1; spi_wait_idle(); delay_ms(1);
    for (int i = 0; i < 10; i++) { SPI(S_CS) = 0; delay_ms(1); SPI(S_CS) = 1; delay_ms(1); }
    delay_ms(10);
    wr(GRR, 1); delay_ms(100); wr(GRR, 0); delay_ms(100);
    id = rd(CIDER);
    puts_("chip ID "); hex(id, 4); putch('\n');
    if ((id & 0xfff0) == 0x8870) break;
  }
  if ((id & 0xfff0) != 0x8870) { puts_("ethtest: NO CHIP\n"); for (;;) ; }
  wr(MARH, 0x0200); wr(MARM, 0x0000); wr(MARL, 0x0001);
  wr(TXFDPR, 0x4000); wr(TXCR, 0x00ee);
  wr(RXFDPR, 0x4000); wr(RXFCTR, 0x0001); wr(RXCR1, 0x7ce0); wr(RXCR2, 0x009c); wr(RXQCR, rc_rxqcr);
  set(P1CR, 1 << 13);                                            // restart auto-negotiation
  wr(FCLWR, 0x0600); wr(FCHWR, 0x0400);
  wr(ISR, 0xffff); wr(IER, 0xe000);
  set(TXCR, 1); set(RXCR1, 1);
  puts_("init: "); preg("MARL", MARL); preg("RXCR1", RXCR1); preg("RXCR2", RXCR2); preg("RXQCR", RXQCR); preg("TXCR", TXCR);
  preg("PMECR", PMECR); preg("P1CR", P1CR); preg("P1MBCR", P1MBCR); putch('\n');
  int link = 0;
  for (int i = 0; i < 16 && !link; i++) {                        // up to 8 s
    delay_ms(500);
    uint16_t s = rd(P1SR);
    puts_("link? "); preg("P1SR", P1SR); preg("P1MBSR", P1MBSR); preg("ISR", ISR); putch('\n');
    link = (s >> 5) & 1;
  }
  uint16_t s = rd(P1SR);
  puts_(link ? "LINK UP: " : "NO LINK: "); puts_(s & 0x400 ? "100" : "10"); puts_(s & 0x200 ? " full" : " half");
  puts_(s & 0x40 ? ", negotiated" : ", NOT negotiated"); puts_("; partner abilities "); hex(s & 0xf, 1); putch('\n');
  uint64_t t0 = ms_now(), t_arp = 0, t_rep = t0;
  for (;;) {
    uint64_t t = ms_now();
    if (!peer_known && t - t_arp >= 1000) { t_arp = t; arp(0, 0, PEER_IP); }
    rx_poll(1);
    if (t - t_rep >= 5000) {
      t_rep = t;
      puts_("@"); dec((t - t0) / 1000); puts_("s tx "); dec(n_tx); puts_(" rx "); dec(n_rx); puts_(" bad "); dec(n_bad); puts_(" own "); dec(n_own);
      puts_(" arp-asked "); dec(n_arp_rq); puts_(" arp-replies "); dec(n_arp_rp); puts_(" pings "); dec(n_ping);
      puts_(" spi-timeouts "); dec(spi_timeouts); putch(' '); preg("P1SR", P1SR); preg("TXMIR", TXMIR); preg("TXSR", TXSR); preg("RXCR1", RXCR1);
      puts_(peer_known ? "PEER-ANSWERED\n" : "no-answer-yet\n");
    }
  }
}
