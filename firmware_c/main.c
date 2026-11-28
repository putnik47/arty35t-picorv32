#include "soc.h"

/* UDP echo-сервер: принятый кадр из ETH_RXBUF отражается обратно отправителю
   через ETH_TXBUF. Оба буфера — независимая память (разные адреса), поэтому
   копирование идёт напрямую rx->tx без промежуточного буфера в RAM (её
   всего 1KB на код+стек, лишний 256-байтный буфер был бы дорог). */

#define ETH_HDR_LEN  14
#define IP_HDR_LEN   20
#define UDP_HDR_LEN  8
#define PAYLOAD_OFF  (ETH_HDR_LEN + IP_HDR_LEN + UDP_HDR_LEN)  /* 42 */
#define MIN_FRAME    60

static inline uint8_t rx_byte(unsigned i) {
    return ((volatile uint8_t *)ETH_RXBUF)[i];
}
static inline void tx_byte(unsigned i, uint8_t v) {
    ((volatile uint8_t *)ETH_TXBUF)[i] = v;
}

static void eth_send(unsigned len) {
    if (len < MIN_FRAME) {
        for (unsigned i = len; i < MIN_FRAME; i++) tx_byte(i, 0);
        len = MIN_FRAME;
    }
    ETH_TXCTRL = len;
    while (ETH_TXCTRL & 1) { }  /* ждём busy=0 */
}

#define OUR_IP    0xC0A8010Au  /* 192.168.1.10 — тот же адрес, что в mii_rx.v */
#define ECHO_PORT 50000u

static void handle_frame(unsigned len) {
    if (len < PAYLOAD_OFF) return;

    unsigned ethertype  = ((unsigned)rx_byte(12) << 8) | rx_byte(13);
    unsigned ip_ihl_ver = rx_byte(14);
    unsigned ip_proto   = rx_byte(23);

    /* Отвечаем только на "обычный" IPv4/UDP без опций (IHL=5) — тот же
       набор допущений, что уже принят в mii_rx.v для этого проекта. */
    if (ethertype != 0x0800 || ip_ihl_ver != 0x45 || ip_proto != 0x11) return;

    /* Без этой проверки сервер отвечал на ЛЮБОЙ IPv4/UDP-кадр в сети —
       включая широковещательные/multicast пакеты (mDNS, SSDP, DHCP),
       адресованные не нам. Отвечаем только на юникаст на наш IP:порт. */
    uint32_t dst_ip = ((uint32_t)rx_byte(30) << 24) | ((uint32_t)rx_byte(31) << 16) |
                       ((uint32_t)rx_byte(32) << 8)  | rx_byte(33);
    unsigned dst_port = ((unsigned)rx_byte(36) << 8) | rx_byte(37);
    if (dst_ip != OUR_IP || dst_port != ECHO_PORT) return;

    /* Dst MAC <- Src MAC отправителя, Src MAC <- наш адрес */
    for (unsigned i = 0; i < 6; i++) tx_byte(i, rx_byte(6 + i));
    tx_byte(6, 0x02); tx_byte(7, 0x00); tx_byte(8, 0x00);
    tx_byte(9, 0x00); tx_byte(10, 0x00); tx_byte(11, 0x01);
    tx_byte(12, 0x08); tx_byte(13, 0x00);

    /* IP-заголовок копируем как есть, кроме перестановки Src<->Dst IP.
       Контрольная сумма при этом остаётся валидной без пересчёта: она
       считается как дополнение суммы 16-битных слов заголовка, а сумма
       не зависит от порядка слагаемых — переставленные местами адреса
       дают ту же сумму. */
    for (unsigned i = 0; i < IP_HDR_LEN; i++)
        tx_byte(ETH_HDR_LEN + i, rx_byte(ETH_HDR_LEN + i));
    for (unsigned i = 0; i < 4; i++) {
        tx_byte(ETH_HDR_LEN + 12 + i, rx_byte(ETH_HDR_LEN + 16 + i));  /* Src IP <- Dst IP */
        tx_byte(ETH_HDR_LEN + 16 + i, rx_byte(ETH_HDR_LEN + 12 + i));  /* Dst IP <- Src IP */
    }

    /* UDP: порты меняем местами, длину копируем, checksum обнуляем —
       для IPv4/UDP ноль означает "не считалась", это допустимо (RFC 768). */
    unsigned udp_off = ETH_HDR_LEN + IP_HDR_LEN;
    tx_byte(udp_off + 0, rx_byte(udp_off + 2));
    tx_byte(udp_off + 1, rx_byte(udp_off + 3));
    tx_byte(udp_off + 2, rx_byte(udp_off + 0));
    tx_byte(udp_off + 3, rx_byte(udp_off + 1));
    tx_byte(udp_off + 4, rx_byte(udp_off + 4));
    tx_byte(udp_off + 5, rx_byte(udp_off + 5));
    tx_byte(udp_off + 6, 0x00);
    tx_byte(udp_off + 7, 0x00);

    for (unsigned i = PAYLOAD_OFF; i < len; i++) tx_byte(i, rx_byte(i));

    eth_send(len);
    uart_puts("echo\r\n");
}

static void boot_blink(void) {
    /* Заметная вспышка всеми светодиодами при каждом старте этой прошивки —
       единственный способ на глаз отличить "новая прошивка реально
       запустилась" от "залил, но не уверен, что заработало", раз обычное
       мигание в основном цикле происходит только эпизодически (по приёму
       кадров) и не сразу после загрузки. */
    for (unsigned i = 0; i < 6; i++) {
        GPIO = (i & 1) ? 0xF : 0x0;
        delay(300000);
    }
    GPIO = 0;
}

/* Байт 0x01 (Ctrl-A) с PC означает "вернись в загрузчик" — переход на
   адрес 0x0 БЕЗ перепрограммирования FPGA через JTAG. Загрузчик сам
   сбрасывает sp при входе (см. crt0.s), так что состояние стека здесь
   не имеет значения — переход чисто односторонний, как обычный вызов.
   ВАЖНО: вызов через "(void(*)(void))0" здесь не годится — компилятор
   трактует вызов по нулевому указателю как UB и просто выкидывает всю
   ветку целиком (проверено дизассемблированием — код не появлялся вовсе).
   Прямая asm-инструкция jalr компилятору "непрозрачна", он её не трогает. */
#define REBOOT_TO_LOADER 0x01
static inline void jump_to_loader(void) {
    __asm__ volatile ("jalr zero, 0(zero)");
}

int main(void) {
    boot_blink();
    uart_puts("UDP echo server on PicoRV32\r\n");
    uint32_t led = 0;
    for (;;) {
        /* UART: эхо набранных символов обратно в терминал */
        int c = uart_getc();
        if (c == REBOOT_TO_LOADER) {
            jump_to_loader();
        } else if (c >= 0) {
            uart_putc((char)c);
            if (c == '\r') uart_putc('\n');
        }

        uint32_t status = ETH_RXSTATUS;
        if (status & 1) {
            unsigned len = (status >> 8) & 0xFF;
            handle_frame(len);
            ETH_RXSTATUS = 1;  /* ACK — разрешить приём следующего кадра */
            led ^= 0xF;
            GPIO = led;
        }
    }
    return 0;
}
