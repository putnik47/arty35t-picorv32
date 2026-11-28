`timescale 1ns / 1ps

// Изолированный тест mdio_ctrl.v: сброс держим всего пару тактов (не
// через reset_gen, у которого ~10.5мс — нецелесообразно для быстрой
// прогонки), проверяем ровно 64-битную последовательность на MDIO.
module tb_mdio;

    reg clk = 0;
    always #5 clk = ~clk;  // 100 МГц

    reg rstn = 0;
    initial begin
        repeat (5) @(posedge clk);
        rstn = 1;
    end

    wire mdc, mdio;

    mdio_ctrl dut (
        .clk  (clk),
        .rstn (rstn),
        .mdc  (mdc),
        .mdio (mdio)
    );

    integer edge_cnt = 0;
    reg [63:0] captured = 64'h0;

    always @(posedge mdc) begin
        captured = {captured[62:0], mdio};
        edge_cnt = edge_cnt + 1;
        if (edge_cnt == 64) begin
            $display("captured=%016h", captured);
            if (captured == {32'hFFFFFFFF, 2'b01, 2'b01, 5'd1, 5'd0, 2'b10, 16'h1200})
                $display("*** MDIO_FRAME_OK ***");
            else
                $display("*** MDIO_FRAME_MISMATCH ***");
            $finish;
        end
    end

    initial begin
        #50000;
        $display("*** TIMEOUT: mdc never reached 64 edges ***");
        $finish;
    end

endmodule
