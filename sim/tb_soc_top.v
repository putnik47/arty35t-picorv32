`timescale 1ns / 1ps

// Отладочный testbench: печатает каждую завершённую транзакцию шины
// (mem_valid && mem_ready), чтобы увидеть по тактам, куда реально идёт PC —
// на железе light-диоды зависли, значит где-то в bnez/jal ошибка адреса,
// и гадать по битам дальше бессмысленно, надо смотреть трассу.
module tb_soc_top;

    reg clk = 0;
    always #5 clk = ~clk;  // 100 МГц

    wire [3:0] led;
    wire       uart_rxd_out;

    // Независимые "PHY-like" такты для MII — в реальности их генерирует
    // микросхема PHY, в симуляции просто гоним свободнобегущие 25 МГц.
    reg eth_tx_clk = 0;
    always #20 eth_tx_clk = ~eth_tx_clk;
    reg eth_rx_clk = 0;
    always #20 eth_rx_clk = ~eth_rx_clk;

    wire eth_tx_en;
    wire [3:0] eth_txd;

    soc_top #(
        .FIRMWARE_FILE("firmware/firmware_sim.hex")
    ) dut (
        .CLK100MHZ    (clk),
        .led          (led),
        .uart_rxd_out (uart_rxd_out),
        .uart_txd_in  (1'b1),  // линия в состоянии "idle" (высокий уровень), RX не тестируем

        .eth_ref_clk (),
        .eth_rstn    (),
        .eth_rx_clk  (eth_rx_clk),
        .eth_rx_dv   (1'b0),   // нет входящих кадров в этом тесте
        .eth_rxd     (4'h0),
        .eth_tx_clk  (eth_tx_clk),
        .eth_tx_en   (eth_tx_en),
        .eth_txd     (eth_txd)
    );

    reg [3:0] eth_txd_prev = 4'h0;
    reg       eth_tx_en_prev = 1'b0;
    always @(posedge eth_tx_clk) begin
        if (eth_tx_en !== eth_tx_en_prev || (eth_tx_en && eth_txd !== eth_txd_prev)) begin
            $display("t=%0t MII_TX en=%b txd=%h", $time, eth_tx_en, eth_txd);
            eth_tx_en_prev <= eth_tx_en;
            eth_txd_prev   <= eth_txd;
        end
    end

    reg mdio_prev = 1'b1;
    integer mdc_edges = 0;
    always @(posedge dut.eth_mdc) begin
        mdc_edges = mdc_edges + 1;
        $display("t=%0t MDC edge #%0d mdio=%b", $time, mdc_edges, dut.eth_mdio);
    end

    reg uart_tx_prev = 1'b1;
    always @(posedge clk) begin
        if (uart_rxd_out !== uart_tx_prev) begin
            $display("t=%0t uart_rxd_out=%b (%s)", $time, uart_rxd_out,
                      uart_rxd_out ? "idle/stop" : "start/data-0");
            uart_tx_prev <= uart_rxd_out;
        end
    end

    reg trap_prev = 1'b0;
    reg [31:0] pc_prev = 32'hFFFFFFFF;

    always @(posedge clk) begin
        if (dut.u_cpu.reg_pc !== pc_prev) begin
            $display("t=%0t reg_pc=%08h", $time, dut.u_cpu.reg_pc);
            pc_prev <= dut.u_cpu.reg_pc;
        end
    end

    always @(posedge clk) begin
        if (dut.mem_valid && dut.mem_ready) begin
            $display("t=%0t addr=%08h wdata=%08h wstrb=%b rdata=%08h instr=%0b trap=%b led=%b",
                      $time, dut.mem_addr, dut.mem_wdata, dut.mem_wstrb, dut.mem_rdata,
                      dut.mem_instr, dut.u_cpu.trap, led);
        end
        trap_prev <= dut.u_cpu.trap;
        if (dut.u_cpu.trap && !trap_prev)
            $display("t=%0t *** TRAP asserted *** pc=%08h", $time, dut.u_cpu.reg_pc);
        if (dut.mem_valid && !dut.mem_ready)
            $display("t=%0t mem_valid waiting, addr=%08h", $time, dut.mem_addr);
    end

    initial begin
        #200000;
        $display("SIM_DONE led=%b trap=%b pc=%08h", led, dut.u_cpu.trap, dut.u_cpu.reg_pc);
        $finish;
    end

endmodule
