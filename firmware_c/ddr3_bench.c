#include "soc.h"

/* Бенчмарк/тест DDR3-тракта: ddr3_arbiter + CPU-порт + генератор трафика
   ddr3_dma. Всё печатается в hex (в rv32i без libgcc нет деления).
   Пропускная способность: байт/такт ui_clk = LEN*16 / CYCLES,
   МБ/с = байт/такт * 83.33 (ui_clk = 333 МГц DDR / 4).

   Вывод:
     ALIAS <маска>      бит i = 1 -> адрес DDR3_BASE + (16<<i) алиасится
     FILL  <cycles>
     CHK <maxout> <errors> <cycles>
     CPU<-DMA <ошибок>
     DMA<-CPU <errors> <first>   ожидается 1 и 10100120
     CONC <errors> <cycles> <cpu_ops>
     PASS / FAIL                                                       */

#define DDR       ((volatile uint32_t *)0x10000000)
#define DMA_CTRL  (*(volatile uint32_t *)0x03000000)
#define DMA_ADDR  (*(volatile uint32_t *)0x03000004)
#define DMA_LEN   (*(volatile uint32_t *)0x03000008)
#define DMA_SEED  (*(volatile uint32_t *)0x0300000C)
#define DMA_MAXO  (*(volatile uint32_t *)0x03000010)
#define DMA_ERR   (*(volatile uint32_t *)0x03000014)
#define DMA_CYC   (*(volatile uint32_t *)0x03000018)
#define DMA_FIRST (*(volatile uint32_t *)0x0300001C)

#define REGION    0x10100000u   /* 1 МБ область для DMA */
#define LINES     65536u        /* 65536 * 16 = 1 МБ */
#define SEED      0x12345678u

static unsigned fails;

static void hex(uint32_t v) {
    uart_putc(' ');
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}
static void nl(void) { uart_puts("\r\n"); }

static uint32_t pat(uint32_t addr, uint32_t seed) {
    return seed ^ (((addr >> 2) & 3u) << 30) ^ (0x2Au << 24) ^ ((addr >> 4) & 0xFFFFFFu);
}

static void dma_start(uint32_t op, uint32_t addr, uint32_t len, uint32_t maxo) {
    DMA_ADDR = addr; DMA_LEN = len; DMA_SEED = SEED; DMA_MAXO = maxo;
    DMA_CTRL = 1u | (op << 1);
}
static void dma_wait(void) { while (DMA_CTRL & 1u) { } }

int main(void) {
    uart_puts("DDR3 ARB BENCH\r\n");

    /* 1. алиасинг: смещения 16 Б .. 128 МБ */
    uint32_t mask = 0;
    DDR[0] = 0xCAFE0000u;
    for (unsigned i = 0; i < 24; i++) DDR[(16u << i) >> 2] = 0x5A5A0000u + i;
    for (unsigned i = 0; i < 24; i++)
        if (DDR[(16u << i) >> 2] != 0x5A5A0000u + i) mask |= 1u << i;
    if (DDR[0] != 0xCAFE0000u) mask |= 1u << 31;
    uart_puts("ALIAS"); hex(mask); nl();
    if (mask) fails++;

    /* 2. FILL 1 МБ, затем CHECK с разной глубиной конвейера */
    dma_start(0, REGION, LINES, 1); dma_wait();
    uart_puts("FILL"); hex(DMA_CYC); nl();
    for (uint32_t m = 1; m <= 32; m <<= 1) {
        dma_start(1, REGION, LINES, m); dma_wait();
        uart_puts("CHK"); hex(m); hex(DMA_ERR); hex(DMA_CYC); nl();
        if (DMA_ERR) fails++;
    }

    /* 3. CPU читает то, что записал DMA */
    unsigned e = 0;
    for (uint32_t a = REGION; a < REGION + 0x100000u; a += 0x1234u * 4) {
        a &= ~3u;
        if (*(volatile uint32_t *)a != pat(a, SEED)) e++;
    }
    uart_puts("CPU<-DMA"); hex(e); nl();
    if (e) fails++;

    /* 4. DMA видит байт, испорченный CPU */
    *(volatile uint8_t *)(REGION + 0x123) = 0xEE;
    dma_start(1, REGION, LINES, 32); dma_wait();
    uart_puts("DMA<-CPU"); hex(DMA_ERR); hex(DMA_FIRST); nl();
    if (DMA_ERR != 1 || DMA_FIRST != REGION + 0x120) fails++;
    *(volatile uint8_t *)(REGION + 0x123) = (uint8_t)(pat(REGION + 0x120, SEED) >> 24);

    /* 5. CPU работает с другой областью, пока DMA гонит CHECK */
    volatile uint32_t *cpu = (volatile uint32_t *)0x10300000u;
    uint32_t ops = 0;
    e = 0;
    dma_start(1, REGION, LINES, 32);
    while (DMA_CTRL & 1u) {
        cpu[ops & 0xFFFF] = ops ^ 0x77770000u;
        if (cpu[ops & 0xFFFF] != (ops ^ 0x77770000u)) e++;
        ops++;
    }
    uart_puts("CONC"); hex(DMA_ERR); hex(DMA_CYC); hex(ops); nl();
    if (DMA_ERR || e) fails++;

    uart_puts(fails ? "FAIL\r\n" : "PASS\r\n");
    for (;;) GPIO = fails ? 0x5u : 0xAu;
    return 0;
}
