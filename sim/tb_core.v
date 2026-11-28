`timescale 1ns / 1ps

// Тестбенч ядра: PicoRV32 с теми же параметрами, что в soc_top, + soc_ram
// (тот же модуль, что идёт в железо) + GPIO-«сигнатура». Программа —
// firmware_c/core_test.c, загружена прямо в RAM с 0x100 (в слове 0 — переход
// на 0x100, загрузчик не нужен). Запуск: sim/run_core_sim.ps1 (прогоняет
// ZERO_WAIT=0 и =1 и сравнивает результаты).
`ifndef ZW
`define ZW 1
`endif
module tb_core;
    reg clk = 0; always #5 clk = ~clk;
    reg resetn = 0; initial #100 resetn = 1;

    wire        mem_valid, mem_instr, mem_la_read;
    wire [31:0] mem_addr, mem_wdata, mem_la_addr;
    wire [3:0]  mem_wstrb;
    wire        ram_ready;
    wire [31:0] ram_rdata;

    wire io_sel   = mem_valid && mem_addr[31:8] == 24'h020000;   // GPIO + UART (UART — заглушка)
    wire gpio_sel = mem_valid && mem_addr == 32'h0200_0000;
    wire mem_ready = ram_ready | io_sel;
    wire [31:0] mem_rdata = ram_ready ? ram_rdata : 32'h0;

    soc_ram #(.WORDS(8192), .INIT_FILE("core_test.hex"), .ZERO_WAIT(`ZW)) u_ram (
        .clk (clk), .mem_valid (mem_valid), .mem_ready_any (mem_ready),
        .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb),
        .mem_la_read (mem_la_read), .mem_la_addr (mem_la_addr),
        .ready (ram_ready), .rdata (ram_rdata)
    );

    picorv32 #(
        .STACKADDR (32'h8000), .PROGADDR_RESET (32'h0),
        .ENABLE_MUL (0), .ENABLE_FAST_MUL (1), .ENABLE_DIV (1),
        .ENABLE_IRQ (0), .COMPRESSED_ISA (0), .BARREL_SHIFTER (1)
    ) u_cpu (
        .clk (clk), .resetn (resetn),
        .mem_valid (mem_valid), .mem_instr (mem_instr), .mem_ready (mem_ready),
        .mem_addr (mem_addr), .mem_wdata (mem_wdata), .mem_wstrb (mem_wstrb),
        .mem_rdata (mem_rdata),
        .mem_la_read (mem_la_read), .mem_la_write (), .mem_la_addr (mem_la_addr),
        .mem_la_wdata (), .mem_la_wstrb (), .irq (32'h0)
    );

    integer n = 0;
    reg [31:0] sig [0:3];
    always @(posedge clk) if (gpio_sel && |mem_wstrb) begin
        sig[n] = mem_wdata; n = n + 1;
        if (n == 4) begin
            $display("ZERO_WAIT=%0d errors=%0d csum=%h cycles=%0d", `ZW, sig[0], sig[1], sig[2]);
            $display(sig[0] == 0 ? "=== CORE TEST PASSED ===" : "=== CORE TEST FAILED ===");
            $finish;
        end
    end

    // доступ мимо RAM и GPIO — ядро повисло бы навсегда
    integer stuck = 0;
    always @(posedge clk) begin
        stuck = (mem_valid && !mem_ready) ? stuck + 1 : 0;
        if (stuck > 100) begin $display("FATAL: bus hang at %h", mem_addr); $finish; end
        if (u_cpu.trap) begin $display("FATAL: CPU trap at pc ~%h", mem_addr); $finish; end
    end
    initial begin #50_000_000; $display("FATAL: timeout"); $finish; end
endmodule
