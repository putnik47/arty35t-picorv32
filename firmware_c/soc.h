#ifndef SOC_H
#define SOC_H

#include <stdint.h>

/* счётчик тактов для бенчмарков: rdcycle (csrrs a0, cycle, x0) */
#define RDCYCLE_WORD ".word 0xc0002573"

#define GPIO       (*(volatile uint32_t *)0x02000000)
#define UART_DIV   (*(volatile uint32_t *)0x02000004)
#define UART_DAT   (*(volatile uint32_t *)0x02000008)

#define ETH_TXBUF  ((volatile uint32_t *)0x02100000)   /* 64 слова = 256 байт */
#define ETH_TXCTRL (*(volatile uint32_t *)0x02100100)  /* write: длина+триггер; read: busy */
#define ETH_RXBUF  ((volatile uint32_t *)0x02100200)   /* 64 слова = 256 байт */
#define ETH_RXSTATUS (*(volatile uint32_t *)0x02100300) /* write: ACK; read: [15:8]=len,[0]=valid */

static inline void uart_putc(char c) {
    UART_DAT = (uint32_t)(uint8_t)c;
}

static inline void uart_puts(const char *s) {
    while (*s) uart_putc(*s++);
}

/* -1 (0xFFFFFFFF), если новых данных нет */
static inline int uart_getc(void) {
    uint32_t v = UART_DAT;
    return (v == 0xFFFFFFFFu) ? -1 : (int)(v & 0xFF);
}

static inline void delay(volatile uint32_t n) {
    while (n--) { }
}

#endif
