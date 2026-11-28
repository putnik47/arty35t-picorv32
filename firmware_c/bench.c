#include "soc.h"

/* Один и тот же бенчмарк для PicoRV32 и VexRiscv (одинаковые адреса BRAM,
   отличается только soc.h с адресом UART). Такты — rdcycle, 100 МГц.
   Печатает такты на элемент (hex и dec):
     RD    чтение 512 слов из BRAM                       (= BRAM в cache_bench)
     RDCHK то же со сверкой с паттерном                  (= LOOP в cache_bench)
     CPY   копирование 1024 слов BRAM -> BRAM
     CRC   побитовый CRC32 по 4 КБ (ветвления, сдвиги)   — на байт
     LCG   1024 шага x = x*1103515245 + 12345 (умножение) — на шаг           */

static inline uint32_t rdcycle(void) {
#ifdef CYCLES
    return CYCLES();                          /* аппаратный счётчик SoC (soc.h) */
#else
    register uint32_t v asm("a0");
    asm volatile(RDCYCLE_WORD : "=r"(v));     /* soc.h */
    return v;
#endif
}
__attribute__((noinline)) static void hex(uint32_t v) {
    uart_putc(' ');
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}
__attribute__((noinline)) static void dec(uint32_t v) {
    char b[11]; int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    uart_putc(' ');
    while (n) uart_putc(b[--n]);
}
static void line(const char *s, uint32_t total, unsigned lg) {
    uart_puts(s); hex(total >> lg); dec(total >> lg); uart_puts(" total"); dec(total); uart_puts("\r\n");
}

static uint32_t pat(uint32_t a, uint32_t s) {
    return s ^ (((a >> 2) & 3u) << 30) ^ (0x2Au << 24) ^ ((a >> 4) & 0xFFFFFFu);
}
static unsigned errs;
__attribute__((noinline)) static uint32_t rd(uint32_t base, unsigned lg, uint32_t st, uint32_t seed, int chk) {
    uint32_t a = base, t0 = rdcycle();
    for (unsigned i = 0; i < (1u << lg); i++, a += st) {
        uint32_t v = *(volatile uint32_t *)a;
        if (chk && v != pat(a, seed)) errs++;
    }
    return rdcycle() - t0;
}

int main(void) {
    uart_puts("BENCH\r\n");
    volatile uint32_t *src = (volatile uint32_t *)0x4000;
    volatile uint32_t *dst = (volatile uint32_t *)0x5000;
    for (unsigned i = 0; i < 1024; i++) src[i] = i * 2654435761u;

    rd(0x000, 9, 4, 0, 0);                       /* прогрев кэшей (у PicoRV32 их нет) */
    line("RD   ", rd(0x000, 9, 4, 0, 0), 9);
    line("RDCHK", rd(0x000, 9, 4, 0x12345678u, 1), 9);

    uint32_t t0 = rdcycle();
    for (unsigned i = 0; i < 1024; i++) dst[i] = src[i];
    line("CPY  ", rdcycle() - t0, 10);
    unsigned bad = 0;
    for (unsigned i = 0; i < 1024; i++) if (dst[i] != i * 2654435761u) bad++;

    const volatile uint8_t *p = (const volatile uint8_t *)0x4000;
    uint32_t crc = 0xFFFFFFFFu;
    t0 = rdcycle();
    for (unsigned i = 0; i < 4096; i++) {
        crc ^= p[i];
        for (int k = 0; k < 8; k++) crc = (crc >> 1) ^ (0xEDB88320u & -(crc & 1));
    }
    line("CRC  ", rdcycle() - t0, 12);

    uint32_t x = 1;
    t0 = rdcycle();
    for (volatile unsigned i = 0; i < 1024; i++) x = x * 1103515245u + 12345u;
    line("LCG  ", rdcycle() - t0, 10);

    uart_puts("CHK"); hex(~crc); hex(x); hex(bad); uart_puts("\r\n");
    uart_puts(bad ? "FAIL\r\n" : "PASS\r\n");
    for (;;) GPIO = bad ? 0x5u : 0xAu;
    return 0;
}
