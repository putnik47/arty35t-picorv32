#include "soc.h"

/* Бенчмарк мини-кэша CPU в ddr3_adapter. Время — в тактах CPU (100 МГц,
   rdcycle), «/слово» = такты >> log2(N), включая сам цикл программы.
   Работает и на старом битстриме без кэша (там HIT/MISS читаются как 0/
   мусор) — для сравнения «до/после».

   Вывод (hex):
     BRAM  <такты/слово>         цикл чтения по внутренней BRAM — «пол»
     SEQ   <такты/слово> <err>   16 КБ подряд, холодный кэш
     LOOP1 <такты/слово>         2 КБ, первый проход (промахи)
     LOOP4 <такты/слово> <err>   2 КБ, четвёртый проход (попадания)
     STRD  <такты/слово>         шаг 4 КБ + 16 Б — каждое чтение промах
     WR    <такты/слово>         запись 4 КБ подряд
     HM    <hits> <misses>       счётчики кэша за всё время
     COH   <err>                 DMA перезаписал закэшированное -> 0
     PASS / FAIL                                                        */

#define DMA_CTRL  (*(volatile uint32_t *)0x03000000)
#define DMA_ADDR  (*(volatile uint32_t *)0x03000004)
#define DMA_LEN   (*(volatile uint32_t *)0x03000008)
#define DMA_SEED  (*(volatile uint32_t *)0x0300000C)
#define DMA_MAXO  (*(volatile uint32_t *)0x03000010)
#define C_HITS    (*(volatile uint32_t *)0x03000020)
#define C_MISS    (*(volatile uint32_t *)0x03000024)

#define R  0x10100000u
#define S1 0x12345678u
#define S2 0x0BADF00Du

static unsigned fails;

static inline uint32_t rdcycle(void) {
    register uint32_t v asm("a0");
    asm volatile(".word 0xc0002573" : "=r"(v));   /* rdcycle a0 */
    return v;
}
__attribute__((noinline)) static void hex(uint32_t v) {
    uart_putc(' ');
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}
static void nl(void) { uart_puts("\r\n"); }
static uint32_t pat(uint32_t a, uint32_t s) {
    return s ^ (((a >> 2) & 3u) << 30) ^ (0x2Au << 24) ^ ((a >> 4) & 0xFFFFFFu);
}
static void fill(uint32_t seed) {
    DMA_ADDR = R; DMA_LEN = 4096; DMA_SEED = seed; DMA_MAXO = 32;
    DMA_CTRL = 1u;
    while (DMA_CTRL & 1u) { }
}

static unsigned errs;
/* читает n=2^lg слов с шагом st; chk — сверять с паттерном seed.
   Возвращает такты на слово. */
__attribute__((noinline)) static uint32_t rd(uint32_t base, unsigned lg, uint32_t st, uint32_t seed, int chk) {
    uint32_t a = base, t0 = rdcycle();
    for (unsigned i = 0; i < (1u << lg); i++, a += st) {
        uint32_t v = *(volatile uint32_t *)a;
        if (chk && v != pat(a, seed)) errs++;
    }
    return (rdcycle() - t0) >> lg;
}
static void line(const char *s, uint32_t v) { uart_puts(s); hex(v); }

int main(void) {
    uart_puts("CB\r\n");
    fill(S1);

    line("BRAM", rd(0x000, 9, 4, 0, 0));   /* 0x000..0x7FF — вся BRAM, дальше адресов нет */ nl();

    errs = 0;
    line("SEQ", rd(R, 12, 4, S1, 1)); hex(errs); nl();

    errs = 0;
    line("LOOP1", rd(R + 0x8000, 9, 4, S1, 1)); nl();
    for (int k = 0; k < 2; k++) rd(R + 0x8000, 9, 4, S1, 1);
    line("LOOP4", rd(R + 0x8000, 9, 4, S1, 1)); hex(errs); nl();
    if (errs) fails++;

    line("STRD", rd(R, 4, 0x1010, S1, 0)); nl();

    volatile uint32_t *w = (volatile uint32_t *)0x10200000u;
    uint32_t t0 = rdcycle();
    for (unsigned i = 0; i < 1024; i++) w[i] = i;
    line("WR", (rdcycle() - t0) >> 10); nl();
    for (unsigned i = 0; i < 1024; i++) if (w[i] != i) fails++;

    line("HM", C_HITS); hex(C_MISS); nl();

    /* когерентность: 2 КБ в кэше, DMA перезаписывает их другим SEED */
    rd(R + 0x8000, 9, 4, S1, 0);
    fill(S2);
    errs = 0;
    rd(R + 0x8000, 9, 4, S2, 1);
    line("COH", errs); nl();
    if (errs) fails++;

    uart_puts(fails ? "FAIL\r\n" : "PASS\r\n");
    for (;;) GPIO = fails ? 0x5u : 0xAu;
    return 0;
}
