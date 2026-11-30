# arty35t-picorv32

**English** | [Русский](README.ru.md)

A SoC on the **Arty A7-35T**: PicoRV32 core (RV32IM), 32 KB BRAM, UART, GPIO, MII Ethernet and 256 MB DDR3 via MIG — with a custom multi-port DDR3 arbiter, a traffic generator (DMA) and a CPU cache. The arbiter's ideas come from [HSSDRC](https://opencores.org/projects/hssdrc), moved one level up, above MIG.

## Block diagram

```
 CLK100MHZ (100 MHz)                      │ ui_clk (83.33 MHz, from MIG)
                                          │
 PicoRV32 ──┬─ BRAM 32 KB (0 wait states) │
  RV32IM    ├─ GPIO / UART / Ethernet     │
            ├─ ddr3_adapter + 4 KB cache ─┼─► port 0 ┐
            └─ ddr3_dma (registers) ──────┼─► port 1 ┴► ddr3_arbiter ─► MIG ─► DDR3L
                                    toggle CDC         round-robin,
                                                       32 reads in flight
```

## Memory map

| Address | What |
|---|---|
| `0x0000_0000` | BRAM 32 KB: `0x0000` boot loader, `0x0100–0x77FF` program, `0x7800–0x7FFF` stack |
| `0x0200_0000` | GPIO → LEDs |
| `0x0200_0004/08` | UART: divider / data (115200) |
| `0x0210_0000` | Ethernet: TX/RX buffers and control |
| `0x0300_0000` | DDR3 DMA: `CTRL ADDR LEN SEED MAXOUT ERRORS CYCLES FIRST`, `0x20/0x24` — CPU cache hits/misses |
| `0x1000_0000` | DDR3, 256 MB window |

## Key modules

- `src/ddr3_arbiter.v` — N ports in front of MIG: round-robin, up to 32 reads in flight, a tag FIFO routes each response back to its port (like `chid` in HSSDRC); 128-bit packet → `app_addr = {0, line, 000}`
- `src/ddr3_adapter.v` — CPU → port 0 bridge with a 4 KB cache (direct-mapped, write-through, posted write)
- `src/ddr3_dma.v` — hardware FILL/CHECK traffic generator with a pattern unique to every address; flushes the CPU cache when done
- `src/soc_ram.v` — zero-wait-state BRAM using PicoRV32's look-ahead interface

## Board measurements (1 MB, DDR3-667 ×16, 1333 MB/s peak)

| | MB/s |
|---|---|
| read, 1 request in flight (like a simple adapter) | 52 |
| read, 32 in flight | 1280 (96 % of peak) |
| write | 1189 |
| DMA read while the CPU is also running | 1152 |

MIG addressing is `ROW_BANK_COLUMN`: with `BANK_ROW_COLUMN`, concurrent CPU and DMA traffic slowed DMA down by 32 %; now it is 11 %.

## CPU: cache and fast core (CPU cycles per word, including loop overhead)

| Test | no cache | + 4 KB cache | + FAST_MUL/DIV/BARREL, zero-wait BRAM |
|---|---|---|---|
| loop over BRAM | 40 | 40 | 27 |
| 16 KB sequential from DDR3 | 108 | 81 | 59 |
| 2 KB from DDR3, cache hits | 108 | 72 | 50 |
| every read a miss | 78 | 78 | 66 |
| write to DDR3 | 30 | 23 | 18 |
| CPU operations during a 1 MB DMA CHECK | 737 | 1026 | 1477 |

The core was checked on the board with `firmware_c/core_test.c`: hardware `mul/mulh*/div*/rem*` and shifts against software reference implementations (including division by 0 and `INT_MIN/-1`), sign-extended byte/halfword loads.

## Build and run

```
vivado -mode batch -source create_project.tcl    # project + MIG generation
powershell -File build_boot.ps1                  # boot loader -> firmware/firmware.hex
vivado -mode batch -source build_bitstream.tcl
powershell -File build_firmware.ps1 -Src firmware_c/ddr3_bench.c
powershell -File reset_and_upload.ps1            # program the FPGA and upload the program over UART
```

Toolchain: clang (`--target=riscv32-unknown-elf -march=rv32im`) + `riscv32-unknown-elf-ld`.

## Simulation

- `sim/run_ddr3_fast.ps1` — arbiter, cache and DMA on a behavioural MIG model (`sim/mig_ui_model.v`), several random seeds
- `sim/run_core_sim.ps1` — the same core test in simulation (`firmware_c/core_test.c`), for BRAM with and without a wait state (the script is ready but has not been run yet — the core was verified on the board)
- `sim/run_ddr3_sim.ps1` — with the real MIG and the Micron DDR3 model (currently hangs in calibration, not finished)

`src/picorv32.v` and `src/simpleuart.v` are from [YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) (ISC).
