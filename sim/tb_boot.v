`timescale 1ns / 1ps

// Проверка полного цикла UART-загрузчика: firmware.hex в BRAM — это ТОЛЬКО
// boot.c (см. build_boot.ps1). Тестбенч сам "отправляет по UART" байты
// firmware_c/app_bytes.hex (маленькая тестовая программа boot_test_app.c,
// собранная build_firmware.ps1), в точности как реальный upload_firmware.ps1
// делал бы с настоящей платой — те же 2 байта длины + сами байты, тот же
// битрейт (115200, 868 тактов/бит при 100 МГц). Если загрузчик корректно
// принимает, кладёт по 0x100 и прыгает туда — тестовая программа выставит
// GPIO=0xA и напечатает "APP" в UART.
module tb_boot;

    reg clk = 0;
    always #5 clk = ~clk;  // 100 МГц

    wire [3:0] led;
    wire       uart_rxd_out;
    reg        uart_txd_in = 1'b1;  // idle

    reg eth_tx_clk = 0;
    always #20 eth_tx_clk = ~eth_tx_clk;
    reg eth_rx_clk = 0;
    always #20 eth_rx_clk = ~eth_rx_clk;

    soc_top #(
        .FIRMWARE_FILE("firmware/firmware_sim.hex")  // здесь — только загрузчик
    ) dut (
        .CLK100MHZ    (clk),
        .led          (led),
        .uart_rxd_out (uart_rxd_out),
        .uart_txd_in  (uart_txd_in),

        .eth_ref_clk (),
        .eth_rstn    (),
        .eth_rx_clk  (eth_rx_clk),
        .eth_rx_dv   (1'b0),
        .eth_rxd     (4'h0),
        .eth_tx_clk  (eth_tx_clk),
        .eth_tx_en   (),
        .eth_txd     ()
    );

    // ---------------------------------------------------------------
    // UART TX от тестбенча к плате (та же схема бит-тайминга, что и
    // simpleuart с DEFAULT_DIV=868 на 100 МГц = 115200 бод)
    // ---------------------------------------------------------------
    localparam integer BIT_NS = 8680;  // 868 циклов * 10 нс/цикл

    task send_byte(input [7:0] b);
        integer i;
        begin
            uart_txd_in = 1'b0;           // старт-бит
            #BIT_NS;
            for (i = 0; i < 8; i = i + 1) begin
                uart_txd_in = b[i];
                #BIT_NS;
            end
            uart_txd_in = 1'b1;           // стоп-бит
            #BIT_NS;
        end
    endtask

    reg [7:0] app_bytes [0:2047];
    reg [15:0] app_len_arr [0:0];
    integer k;

    initial begin
        $readmemh("firmware_c/app_bytes.hex", app_bytes);
        $readmemh("firmware_c/app_len.hex", app_len_arr);
    end

    initial begin
        uart_txd_in = 1'b1;
        // Важно: нельзя слать данные сразу после сброса — пока загрузчик
        // печатает "BOOT\r\n" (~520 мкс), он ещё не читает UART_DAT, а
        // приёмный регистр simpleuart однобайтовый БЕЗ защиты от перезаписи
        // (новый принятый байт затирает предыдущий, если software не успел
        // забрать его читением) — оба байта длины были бы потеряны. Ждём,
        // пока полностью пройдёт печать баннера, прежде чем начинать
        // отправку — тот же принцип использует upload_firmware.ps1 на
        // реальном железе (ждёт "BOOT" в открытом порту).
        #700000;
        send_byte(app_len_arr[0][7:0]);
        send_byte(app_len_arr[0][15:8]);
        for (k = 0; k < app_len_arr[0]; k = k + 1) send_byte(app_bytes[k]);
        $display("t=%0t UART upload finished (%0d bytes)", $time, app_len_arr[0]);
    end

    // ---------------------------------------------------------------
    // Мониторинг
    // ---------------------------------------------------------------
    reg uart_tx_prev = 1'b1;
    always @(posedge clk) begin
        if (uart_rxd_out !== uart_tx_prev) begin
            $display("t=%0t uart_rxd_out=%b (%s)", $time, uart_rxd_out,
                      uart_rxd_out ? "idle/stop" : "start/data-0");
            uart_tx_prev <= uart_rxd_out;
        end
    end

    reg [3:0] led_prev = 4'h0;
    always @(posedge clk) begin
        if (led !== led_prev) begin
            $display("t=%0t led=%h", $time, led);
            led_prev <= led;
        end
    end

    reg trap_prev = 1'b0;
    always @(posedge clk) begin
        if (dut.u_cpu.trap && !trap_prev)
            $display("t=%0t *** TRAP asserted *** pc=%08h", $time, dut.u_cpu.reg_pc);
        trap_prev <= dut.u_cpu.trap;
    end

    reg [31:0] pc_prev = 32'hFFFFFFFF;
    always @(posedge clk) begin
        if (dut.u_cpu.reg_pc !== pc_prev) begin
            $display("t=%0t reg_pc=%08h", $time, dut.u_cpu.reg_pc);
            pc_prev <= dut.u_cpu.reg_pc;
        end
    end

    initial begin
        #12000000;  // приём 96 байт (~96*10*8680нс ~= 8.3мс) + печать "APP" + запас
        $display("SIM_DONE led=%b trap=%b pc=%08h", led, dut.u_cpu.trap, dut.u_cpu.reg_pc);
        $finish;
    end

endmodule
