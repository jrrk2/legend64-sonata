// SPDX-License-Identifier: Apache-2.0
// The Sonata's microSD slot from the monitor (LiteSDCard: fpga/rtl/legend_sd.sv, fpga/litesdcard/csr.csv), for
// judging the hardware before Linux has it. sd_report() ('c') writes nothing to the card: the registers, the
// card-detect pin, the interrupt line, the card's initialisation (CMD0, 8, ACMD41, CMD2, 3, 9, 7), its SCR over
// one data line and block 0 over four, both by the core's DMA into main memory, the processor reading what the
// DMA wrote over what it had itself just written there (so through the cache). The memory used is 2 KiB below
// the top of RAM, put back afterwards; the core's timeouts and width setting are left as reset left them.
// With -DSD_WRITE_TEST (the simulation's monitor only) 'C' also writes blocks 100 and 200..203 and reads them back.
#define SD(o)        REG32(0x4000f000UL + (o))
#define SD_SCRATCH   SD(0x004)
#define SD_CD        SD(0x800)             /* 0: a card is in the slot */
#define SD_DIV       SD(0x804)
#define SD_INIT      SD(0x808)
#define SD_CMD_TMO   SD(0x80c)
#define SD_DAT_TMO   SD(0x814)
#define SD_WIDTH     SD(0x818)             /* 0: one data line, 1: four */
#define SD_ARG       SD(0x81c)
#define SD_CMD       SD(0x820)
#define SD_SEND      SD(0x824)
#define SD_RSP(i)    SD(0x828 + 4 * (i))   /* 0: bits 127:96 ... 3: bits 31:0 (a short response is in 3) */
#define SD_CMD_EVT   SD(0x838)             /* 1 done, 2 error, 4 timeout, 8 CRC */
#define SD_DAT_EVT   SD(0x83c)
#define SD_BLKLEN    SD(0x840)
#define SD_BLKCNT    SD(0x844)
#define SD_RD(o)     SD(0x848 + (o))       /* card to memory: 0 base high, 4 base low, 8 length, 0xc enable, 0x10 done */
#define SD_WR(o)     SD(0x868 + (o))       /* memory to card, the same */
#define SD_EV_PEND   SD(0x88c)
#define SD_EV_EN     SD(0x890)
#define SD_BUF       (DDR_BASE + DDR_SIZE - 0x800)
#define PLIC(o)      REG32(0x0c000000UL + (o))
enum { SD_NONE = 0, SD_SHORT = 1, SD_LONG = 2, SD_BUSY = 3, SD_READ = 1 << 5, SD_WRITE = 2 << 5 };
static int sd_hc;                          // the card takes block numbers (else byte addresses)
static uint32_t sd_rca;

static void sd_clock(uint32_t hz) { uint32_t d = (CLOCK_HZ + hz - 1) / hz; SD_DIV = d < 2 ? 2 : d > 256 ? 256 : d; }
// 0, or the event bits that say what went wrong (data events << 4; 0x100 the DMA did not finish)
static int sd_cmd(uint32_t cmd, uint32_t arg, uint32_t how) {
  uint32_t e;
  SD_ARG = arg; SD_CMD = cmd << 8 | how; SD_SEND = 1;
  while (!((e = SD_CMD_EVT) & 1)) ;
  if (e != 1) return e;
  if (how >> 5) {
    while (!((e = SD_DAT_EVT) & 1)) ;
    if (e != 1) return e << 4;
    volatile uint32_t *done = (how >> 5) == 1 ? &SD_RD(0x10) : &SD_WR(0x10);
    for (uint64_t t0 = MTIME; !(*done & 1); ) if (MTIME - t0 > CLOCK_HZ / 10) return 0x100;
  }
  return 0;
}
static int sd_acmd(uint32_t cmd, uint32_t arg, uint32_t how) {
  int e = sd_cmd(55, sd_rca << 16, SD_SHORT);
  return e ? e : sd_cmd(cmd, arg, how);
}
static void sd_dma(int to_card, uint64_t addr, uint32_t len, uint32_t blklen) {
  uint32_t o = to_card ? 0x20 : 0;
  SD_RD(o + 0xc) = 0; SD_RD(o + 0) = addr >> 32; SD_RD(o + 4) = (uint32_t)addr; SD_RD(o + 8) = len; SD_RD(o + 0xc) = 1;
  SD_BLKLEN = blklen; SD_BLKCNT = len / blklen;
}
static int sd_fail(const char *what, int e) {
  puts_("  SD "); puts_(what); puts_(": FAILED (");
  puts_(e & 0x100 ? "the DMA did not finish" : e & 0x44 ? "no answer" : e & 0x88 ? "CRC" : e & 0x20 ? "the card did not take the data" : "error");
  puts_(", events "); puthex(e, 3); puts_(")\n");
  return 0;
}
static int sd_init(void) {
  int e, n;
  uint32_t r[4];
  sd_rca = 0; sd_hc = 0;
  sd_clock(400000); SD_INIT = 1; wait_ms(1);
  sd_cmd(0, 0, SD_NONE);
  int v2 = !sd_cmd(8, 0x1aa, SD_SHORT) && (SD_RSP(3) & 0xfff) == 0x1aa;
  for (n = 1; ; n++) {
    if ((e = sd_acmd(41, 0x00ff8000 | (v2 ? 1u << 30 : 0), SD_SHORT))) return sd_fail("ACMD41", e);
    if (SD_RSP(3) >> 31) break;
    if (n == 1000) { puts_("  SD: the card stays busy (OCR "); puthex(SD_RSP(3), 8); puts_(")\n"); return 0; }
    wait_ms(1);
  }
  sd_hc = (SD_RSP(3) >> 30) & 1;
  puts_("  SD card: OCR "); puthex(SD_RSP(3), 8); puts_(sd_hc ? " (block addressed" : " (byte addressed");
  puts_(v2 ? ", answers CMD8), ready after " : ", no CMD8), ready after "); putdec(n); puts_(n == 1 ? " try\n" : " tries\n");
  if ((e = sd_cmd(2, 0, SD_LONG))) return sd_fail("CMD2", e);
  puts_("  CID "); for (int i = 0; i < 4; i++) puthex(SD_RSP(i), 8);
  if ((e = sd_cmd(3, 0, SD_SHORT))) return sd_fail("CMD3", e);
  sd_rca = SD_RSP(3) >> 16;
  if ((e = sd_cmd(9, sd_rca << 16, SD_LONG))) return sd_fail("CMD9", e);
  for (int i = 0; i < 4; i++) r[i] = SD_RSP(i);
  puts_("\n  CSD "); for (int i = 0; i < 4; i++) puthex(r[i], 8);
  uint64_t blocks = (r[0] >> 30) == 1 ? ((uint64_t)((r[1] & 0x3f) << 16 | r[2] >> 16) + 1) << 10
                  : (uint64_t)(((r[1] & 0x3ff) << 2 | r[2] >> 30) + 1) << (((r[2] >> 15) & 7) + 2 + ((r[1] >> 16) & 15) - 9);
  puts_(": "); putdec(blocks); puts_(" blocks, "); putsize(blocks << 9); puts_(", RCA "); puthex(sd_rca, 4); putch('\n');
  if ((e = sd_cmd(7, sd_rca << 16, SD_BUSY))) return sd_fail("CMD7", e);
  return 1;
}
static uint32_t sd_sum(const uint8_t *p, int n) { uint32_t s = 0; while (n--) s = s * 31 + *p++; return s; }
static int sd_report(void) {
  static uint8_t keep[1024];
  volatile uint8_t *buf = (volatile uint8_t *)SD_BUF;
  uint32_t t_cmd = SD_CMD_TMO, t_dat = SD_DAT_TMO, s = SD_SCRATCH;
  int e, ok = 0;
  SD_SCRATCH = 0xdeadbeef;
  puts_("  SD host registers: "); puts_(s == 0x12345678 && SD_SCRATCH == 0xdeadbeef ? "OK" : "FAILED");
  SD_SCRATCH = 0x12345678;
  // the interrupt line: the "transfer done" event is a level, set while the core is idle; through the PLIC (source 4)
  SD_EV_EN = 8; PLIC(4 * 4) = 1; PLIC(0x2000) = 1 << 4;
  uint32_t claim = PLIC(0x200004);
  PLIC(0x200004) = claim; SD_EV_EN = 0; PLIC(0x2000) = 0; PLIC(4 * 4) = 0;
  puts_(claim == 4 ? ", interrupt OK" : ", interrupt FAILED");
  puts_(SD_CD & 1 ? ", no card in the slot\n" : ", a card is in the slot\n");
  if (SD_CD & 1) return 0;
  for (int i = 0; i < 1024; i++) keep[i] = buf[i];
  SD_CMD_TMO = CLOCK_HZ / 4; SD_DAT_TMO = CLOCK_HZ / 2;
  if (sd_init()) {
    sd_clock(25000000);
    // the SCR, eight bytes on one data line
    for (int i = 0; i < 8; i++) buf[i] = 0xa5;
    SD_WIDTH = 0; sd_dma(0, SD_BUF, 8, 8);
    e = sd_acmd(51, 0, SD_SHORT | SD_READ);
    SD_WIDTH = 1;
    if (e) sd_fail("SCR (one data line)", e);
    else { puts_("  SCR "); for (int i = 0; i < 8; i++) puthex(buf[i], 2); puts_(" (one data line)\n"); }
    // block 0 on four
    if ((e = sd_acmd(6, 2, SD_SHORT))) sd_fail("ACMD6", e);
    else {
      for (int i = 0; i < 1024; i++) buf[i] = 0x5a;
      sd_dma(0, SD_BUF + 256, 512, 512);
      if ((e = sd_cmd(17, 0, SD_SHORT | SD_READ))) sd_fail("block 0 (four data lines)", e);
      else {
        const uint8_t *b = (const uint8_t *)SD_BUF;
        int clean = 1;
        for (int i = 0; i < 256; i++) if (b[i] != 0x5a || b[768 + i] != 0x5a) clean = 0;
        puts_("  SD block 0: checksum "); puthex(sd_sum(b + 256, 512), 8); puts_(", signature "); puthex(b[766] << 8 | b[767], 4);
        puts_(clean ? "\n" : " -- THE MEMORY ROUND IT WAS CHANGED\n");
        for (int p = 0; p < 4; p++) {
          const uint8_t *q = b + 256 + 446 + 16 * p;
          if (!q[4]) continue;
          puts_("    partition "); putdec(p + 1); puts_(": type "); puthex(q[4], 2); puts_(", from block "); putdec(rdle32(q + 8));
          puts_(", "); putsize((uint64_t)rdle32(q + 12) << 9); putch('\n');
        }
        ok = clean;
      }
    }
  }
  SD_CMD_TMO = t_cmd; SD_DAT_TMO = t_dat; SD_RD(0xc) = 0;
  for (int i = 0; i < 1024; i++) buf[i] = keep[i];
  return ok;
}
#ifdef SD_WRITE_TEST
static uint8_t sd_pat(uint32_t blk, int i) { return (uint8_t)((i * 7 + blk * 13 + 5) ^ (i >> 3)); }
static void sd_write_test(void) {
  volatile uint8_t *buf = (volatile uint8_t *)(DDR_BASE + 0x100000);
  uint32_t m = sd_hc ? 1 : 512;
  int e, bad = 0;
  if (!sd_report()) return;
  for (int i = 0; i < 512; i++) buf[i] = sd_pat(100, i);
  sd_dma(1, DDR_BASE + 0x100000, 512, 512);
  if ((e = sd_cmd(24, 100 * m, SD_SHORT | SD_WRITE))) { sd_fail("writing a block", e); return; }
  for (int i = 0; i < 2048; i++) buf[i] = sd_pat(200 + i / 512, i % 512);
  sd_dma(1, DDR_BASE + 0x100000, 2048, 512);
  if ((e = sd_cmd(25, 200 * m, SD_SHORT | SD_WRITE)) || (e = sd_cmd(12, 0, SD_BUSY))) { sd_fail("writing four blocks", e); return; }
  for (int i = 0; i < 2048; i++) buf[4096 + i] = 0;
  sd_dma(0, DDR_BASE + 0x101000, 2048, 512);
  if ((e = sd_cmd(18, 200 * m, SD_SHORT | SD_READ)) || (e = sd_cmd(12, 0, SD_BUSY))) { sd_fail("reading four blocks", e); return; }
  for (int i = 0; i < 2048; i++) if (buf[4096 + i] != sd_pat(200 + i / 512, i % 512)) bad++;
  sd_dma(0, DDR_BASE + 0x101000, 512, 512);
  if ((e = sd_cmd(17, 100 * m, SD_SHORT | SD_READ))) { sd_fail("reading a block", e); return; }
  for (int i = 0; i < 512; i++) if (buf[4096 + i] != sd_pat(100, i)) bad++;
  SD_RD(0xc) = 0; SD_WR(0xc) = 0;
  puts_("  SD write test: "); if (bad) { putdec(bad); puts_(" bytes differ: FAILED\n"); } else puts_("OK\n");
}
#endif
