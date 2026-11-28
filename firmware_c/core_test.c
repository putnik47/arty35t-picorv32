#include "soc.h"

/* Самопроверяющий тест ядра после включения ENABLE_FAST_MUL / ENABLE_DIV /
   BARREL_SHIFTER и BRAM без такта ожидания. Аппаратные инструкции (через
   inline asm — компилятор не должен «помогать») сверяются с программными
   эталонами на rv32i-операциях, включая крайние случаи из спецификации
   RISC-V. Плюс байтовые/полусловные load/store со знаковым расширением и
   рекурсия на стеке.

   Итог пишется в GPIO (тестбенч sim/tb_core.v их ловит, на плате видно
   по светодиодам и по UART):
     GPIO = число ошибок; GPIO = контрольная сумма; GPIO = такты; GPIO = 0xD0D0D0D0 */

static inline uint32_t rdcycle(void) {
    register uint32_t v asm("a0");
    asm volatile(".word 0xc0002573" : "=r"(v));
    return v;
}

#define OP(name) static inline uint32_t hw_##name(uint32_t a, uint32_t b) { \
    uint32_t r; asm volatile(#name " %0,%1,%2" : "=r"(r) : "r"(a), "r"(b)); return r; }
OP(mul) OP(mulh) OP(mulhsu) OP(mulhu) OP(div) OP(divu) OP(rem) OP(remu)
OP(sll) OP(srl) OP(sra)

static void hex(uint32_t v) {
    uart_putc(' ');
    for (int i = 28; i >= 0; i -= 4) uart_putc("0123456789abcdef"[(v >> i) & 15]);
}

static unsigned errs;
static uint32_t csum;
static void chk(uint32_t hw, uint32_t ref) {
    csum = (csum << 5 | csum >> 27) ^ hw;
    if (hw != ref) errs++;
}

/* --- программные эталоны: только сложение/вычитание/сравнение --- */
static void umul64(uint32_t a, uint32_t b, uint32_t *lo, uint32_t *hi) {
    uint32_t l = 0, h = 0, ah = 0, al = a;
    for (volatile int i = 0; i < 32; i++) {
        if (b & 1) {
            uint32_t nl = l + al;
            h += ah + (nl < l);
            l = nl;
        }
        ah = ah + ah + (al >> 31);   /* (ah:al) <<= 1 */
        al = al + al;
        b >>= 1;
    }
    *lo = l; *hi = h;
}
static uint32_t ref_mulh(uint32_t a, uint32_t b, int sa, int sb) {
    uint32_t lo, hi;
    umul64(a, b, &lo, &hi);
    if (sa && (int32_t)a < 0) hi -= b;      /* поправка за знак */
    if (sb && (int32_t)b < 0) hi -= a;
    return hi;
}
static void udivrem(uint32_t n, uint32_t d, uint32_t *q, uint32_t *r) {
    if (d == 0) { *q = 0xFFFFFFFFu; *r = n; return; }
    uint32_t qq = 0, rr = 0;
    for (volatile int i = 31; i >= 0; i--) {
        rr = rr + rr + ((n >> i) & 1);
        qq = qq + qq;
        if (rr >= d) { rr -= d; qq |= 1; }
    }
    *q = qq; *r = rr;
}
static void sdivrem(uint32_t n, uint32_t d, uint32_t *q, uint32_t *r) {
    if (d == 0) { *q = 0xFFFFFFFFu; *r = n; return; }
    if (n == 0x80000000u && d == 0xFFFFFFFFu) { *q = n; *r = 0; return; }
    int nn = (int32_t)n < 0, dn = (int32_t)d < 0;
    uint32_t uq, ur;
    udivrem(nn ? -n : n, dn ? -d : d, &uq, &ur);
    *q = (nn ^ dn) ? -uq : uq;
    *r = nn ? -ur : ur;
}
static uint32_t ref_sll(uint32_t v, uint32_t s) { for (volatile uint32_t i = 0; i < (s & 31); i++) v = v + v; return v; }
static uint32_t ref_srl(uint32_t v, uint32_t s) { for (volatile uint32_t i = 0; i < (s & 31); i++) v = (v >> 1); return v; }
static uint32_t ref_sra(uint32_t v, uint32_t s) {
    for (volatile uint32_t i = 0; i < (s & 31); i++) v = (v >> 1) | (v & 0x80000000u);
    return v;
}

static uint32_t fib(uint32_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static const uint32_t edge[] = { 0, 1, 2, 3, 7, 0x7FFFFFFFu, 0x80000000u, 0x80000001u,
                                 0xFFFFFFFFu, 0xFFFFFFFEu, 0x12345678u, 0xDEADBEEFu };
#define NEDGE (sizeof(edge) / sizeof(edge[0]))

static void test_pair(uint32_t a, uint32_t b) {
    uint32_t lo, hi, q, r;
    umul64(a, b, &lo, &hi);
    chk(hw_mul(a, b), lo);
    chk(hw_mulhu(a, b), hi);
    chk(hw_mulh(a, b), ref_mulh(a, b, 1, 1));
    chk(hw_mulhsu(a, b), ref_mulh(a, b, 1, 0));
    udivrem(a, b, &q, &r);
    chk(hw_divu(a, b), q);
    chk(hw_remu(a, b), r);
    sdivrem(a, b, &q, &r);
    chk(hw_div(a, b), q);
    chk(hw_rem(a, b), r);
    chk(hw_sll(a, b), ref_sll(a, b));
    chk(hw_srl(a, b), ref_srl(a, b));
    chk(hw_sra(a, b), ref_sra(a, b));
}

int main(void) {
    uint32_t t0 = rdcycle();

    for (unsigned i = 0; i < NEDGE; i++)
        for (unsigned j = 0; j < NEDGE; j++)
            test_pair(edge[i], edge[j]);

    uint32_t x = 0x1234567u;
    for (int i = 0; i < 200; i++) {
        uint32_t a = x = x * 1103515245u + 12345u;
        uint32_t b = x = x * 1103515245u + 12345u;
        test_pair(a, (i & 3) ? b : (b >> (i & 31)));
    }

    /* байт/полуслово/слово со знаковым расширением, буфер в верхней RAM */
    volatile uint8_t  *b8  = (volatile uint8_t  *)0x6000;
    volatile uint16_t *b16 = (volatile uint16_t *)0x6000;
    volatile int8_t   *s8  = (volatile int8_t   *)0x6000;
    volatile int16_t  *s16 = (volatile int16_t  *)0x6000;
    volatile uint32_t *b32 = (volatile uint32_t *)0x6000;
    for (unsigned i = 0; i < 64; i++) b8[i] = (uint8_t)(i * 37 + 0x80);
    for (unsigned i = 0; i < 64; i++) chk(b8[i], (uint8_t)(i * 37 + 0x80));
    for (unsigned i = 0; i < 64; i++) chk((uint32_t)(int32_t)s8[i], (uint32_t)(int32_t)(int8_t)(i * 37 + 0x80));
    for (unsigned i = 0; i < 32; i++)
        chk(b16[i], (uint16_t)(b8[2*i] | (b8[2*i+1] << 8)));
    for (unsigned i = 0; i < 32; i++) chk((uint32_t)(int32_t)s16[i], (uint32_t)(int32_t)(int16_t)b16[i]);
    for (unsigned i = 0; i < 16; i++)
        chk(b32[i], b16[2*i] | ((uint32_t)b16[2*i+1] << 16));
    b16[3] = 0xBEEF; chk(b32[1] >> 16, 0xBEEF);
    b8[5] = 0x42;    chk((b32[1] >> 8) & 0xFF, 0x42);

    chk(fib(18), 2584);

    uint32_t cyc = rdcycle() - t0;
    uart_puts("CORE errs"); hex(errs); uart_puts(" csum"); hex(csum); uart_puts(" cycles"); hex(cyc);
    uart_puts(errs ? "\r\nFAIL\r\n" : "\r\nPASS\r\n");
    GPIO = errs;
    GPIO = csum;
    GPIO = cyc;
    GPIO = 0xD0D0D0D0u;
    for (;;) GPIO = errs ? 0x5u : 0xAu;
    return 0;
}
