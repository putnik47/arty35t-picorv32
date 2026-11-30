# arty35t-picorv32

[English](README.md) | **Русский**

SoC на **Arty A7-35T**: ядро PicoRV32 (RV32IM), 32 КБ BRAM, UART, GPIO, Ethernet MII и DDR3 256 МБ через MIG — с собственным многоканальным арбитром DDR3, генератором трафика (DMA) и кэшем CPU. Идеи арбитра взяты из [HSSDRC](https://opencores.org/projects/hssdrc) и перенесены на уровень выше MIG.

## Схема

```
 CLK100MHZ (100 МГц)                     │ ui_clk (83,33 МГц, от MIG)
                                         │
 PicoRV32 ──┬─ BRAM 32 КБ (0 тактов ожид.)│
  RV32IM    ├─ GPIO / UART / Ethernet     │
            ├─ ddr3_adapter + кэш 4 КБ ───┼─► порт 0 ┐
            └─ ddr3_dma (регистры) ───────┼─► порт 1 ┴► ddr3_arbiter ─► MIG ─► DDR3L
                                    toggle-CDC         round-robin,
                                                       32 чтения в полёте
```

## Карта адресов

| Адрес | Что |
|---|---|
| `0x0000_0000` | BRAM 32 КБ: `0x0000` загрузчик, `0x0100–0x77FF` программа, `0x7800–0x7FFF` стек |
| `0x0200_0000` | GPIO → светодиоды |
| `0x0200_0004/08` | UART: делитель / данные (115200) |
| `0x0210_0000` | Ethernet: буферы TX/RX и управление |
| `0x0300_0000` | DMA DDR3: `CTRL ADDR LEN SEED MAXOUT ERRORS CYCLES FIRST`, `0x20/0x24` — попадания/промахи кэша CPU |
| `0x1000_0000` | DDR3, окно 256 МБ |

## Ключевые модули

- `src/ddr3_arbiter.v` — N портов перед MIG: round-robin, до 32 чтений «в полёте», tag-FIFO возвращает ответ нужному порту (аналог `chid` у HSSDRC); пакет 128 бит → `app_addr = {0, line, 000}`
- `src/ddr3_adapter.v` — мост CPU → порт 0 с кэшем 4 КБ (direct-mapped, write-through, отложенная запись)
- `src/ddr3_dma.v` — аппаратный генератор трафика FILL/CHECK с паттерном, уникальным для каждого адреса; сбрасывает кэш CPU по окончании
- `src/soc_ram.v` — BRAM без такта ожидания через look-ahead интерфейс PicoRV32

## Замеры на плате (1 МБ, DDR3-667 ×16, пик 1333 МБ/с)

| | МБ/с |
|---|---|
| чтение, 1 запрос в полёте (как простой адаптер) | 52 |
| чтение, 32 в полёте | 1280 (96 % пика) |
| запись | 1189 |
| чтение DMA при одновременной работе CPU | 1152 |

Адресация MIG — `ROW_BANK_COLUMN`: с `BANK_ROW_COLUMN` одновременная работа CPU и DMA замедляла DMA на 32 %, стало 11 %.

## CPU: кэш и быстрое ядро (такты CPU на слово, с накладными расходами цикла)

| Тест | без кэша | + кэш 4 КБ | + FAST_MUL/DIV/BARREL, BRAM без ожидания |
|---|---|---|---|
| цикл по BRAM | 40 | 40 | 27 |
| 16 КБ из DDR3 подряд | 108 | 81 | 59 |
| 2 КБ из DDR3, попадания в кэш | 108 | 72 | 50 |
| каждое чтение — промах | 78 | 78 | 66 |
| запись в DDR3 | 30 | 23 | 18 |
| операций CPU за время DMA CHECK 1 МБ | 737 | 1026 | 1477 |

Ядро проверено на плате `firmware_c/core_test.c`: аппаратные `mul/mulh*/div*/rem*` и сдвиги против программных эталонов (включая деление на 0 и `INT_MIN/-1`), байт/полуслово со знаковым расширением.

## Сборка и запуск

```
vivado -mode batch -source create_project.tcl    # проект + генерация MIG
powershell -File build_boot.ps1                  # загрузчик -> firmware/firmware.hex
vivado -mode batch -source build_bitstream.tcl
powershell -File build_firmware.ps1 -Src firmware_c/ddr3_bench.c
powershell -File reset_and_upload.ps1            # прошить FPGA и залить программу по UART
```

Тулчейн: clang (`--target=riscv32-unknown-elf -march=rv32im`) + `riscv32-unknown-elf-ld`.

## Симуляция

- `sim/run_ddr3_fast.ps1` — арбитр, кэш и DMA на поведенческой модели MIG (`sim/mig_ui_model.v`), несколько случайных сидов
- `sim/run_core_sim.ps1` — тот же тест ядра в симуляции (`firmware_c/core_test.c`) для BRAM с тактом ожидания и без (скрипт готов, но ещё не прогонялся — ядро проверено на плате)
- `sim/run_ddr3_sim.ps1` — с настоящим MIG и моделью DDR3 Micron (сейчас зависает на калибровке, не доведено)

`src/picorv32.v` и `src/simpleuart.v` — из [YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) (ISC).
