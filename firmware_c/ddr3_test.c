#include "soc.h"

/* Тест DDR3 через ddr3_adapter.v: окно начинается с DDR3_BASE=0x10000000.
   1) Пишем N слов известным паттерном, читаем обратно, сверяем.
   2) Проверяем частичную запись байтом (через app_wdf_mask) — если
      маскирование в адаптере сломано, соседние байты в том же 32-битном
      слове или соседних лейнах 128-битного пакета будут испорчены. */

#define DDR3_BASE 0x10000000u
#define N_WORDS   64u

int main(void) {
    uart_puts("DDR3 test\r\n");

    volatile uint32_t *mem  = (volatile uint32_t *)DDR3_BASE;
    volatile uint8_t  *mem8 = (volatile uint8_t  *)DDR3_BASE;
    unsigned errors = 0;

    for (unsigned i = 0; i < N_WORDS; i++) {
        mem[i] = 0xA5000000u + i;
    }
    for (unsigned i = 0; i < N_WORDS; i++) {
        if (mem[i] != 0xA5000000u + i) errors++;
    }
    uart_puts(errors ? "WORD_FAIL\r\n" : "WORD_OK\r\n");

    /* частичная запись: меняем только байт 1 внутри слова 0 (0xA5000000),
       ожидаем 0xA50011|00 -> т.е. только этот байт должен измениться */
    unsigned word_errs = errors;
    mem8[1] = 0x11;
    uint32_t v = mem[0];
    if (v != 0xA5001100u) errors++;
    /* проверяем и соседей — слово 1 не должно было тронуться */
    if (mem[1] != 0xA5000001u) errors++;
    uart_puts((errors != word_errs) ? "BYTE_FAIL\r\n" : "BYTE_OK\r\n");

    uart_puts(errors ? "DDR3_FAIL\r\n" : "DDR3_OK\r\n");

    uint32_t led = errors ? 0x5u : 0xAu;
    for (;;) {
        GPIO = led;
    }
    return 0;
}
