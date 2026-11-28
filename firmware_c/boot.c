#include "soc.h"

/* UART-загрузчик: единственная программа, которая когда-либо зашивается в
   firmware.hex при синтезе. После сброса ждёт по UART 2 байта длины
   (little-endian), затем сами байты — кладёт их по адресу 0x100 (сразу
   после себя, см. link_app.ld) и передаёт туда управление. Так новую
   пользовательскую прошивку можно залить без пересборки битстрима —
   только build_firmware.ps1 + upload_firmware.ps1. */

#define APP_ADDR 0x100u

typedef void (*entry_fn)(void);

static inline uint8_t uart_getc_block(void) {
    int c;
    while ((c = uart_getc()) < 0) { }
    return (uint8_t)c;
}

int main(void) {
    uart_puts("BOOT\r\n");

    unsigned lo = uart_getc_block();
    unsigned hi = uart_getc_block();
    unsigned len = lo | (hi << 8);

    volatile uint8_t *dst = (volatile uint8_t *)APP_ADDR;
    for (unsigned i = 0; i < len; i++) {
        dst[i] = uart_getc_block();
    }

    uart_puts("RUN\r\n");
    ((entry_fn)APP_ADDR)();

    for (;;) { }
    return 0;
}
