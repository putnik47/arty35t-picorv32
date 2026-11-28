`timescale 1ns / 1ps

// Однократная запись в BMCR (регистр 0) PHY через MDIO сразу после снятия
// сброса: AutoNegEnable=1, RestartAutoNeg=1 (0x1200). Нужна, потому что
// исходное auto-negotiation могло стартовать ещё во время конфигурации
// FPGA и упасть в parallel detection -> half duplex, при котором MII PHY
// обязан (по спецификации) зеркалить TX на RX для обнаружения коллизий —
// из-за этого мы видели свои же исходящие кадры на приёме.
//
// PHY_ADDR подобран по распространённой практике для плат этого класса;
// если после прошивки поведение не изменилось — первое, что проверить,
// это PHY_ADDR (частые варианты: 0 или 1). Ошибка в адресе не ломает
// ничего — PHY просто не отреагирует на кадр, адресованный не ему.
module mdio_ctrl #(
    parameter [4:0]  PHY_ADDR = 5'd1,
    parameter [4:0]  REG_ADDR = 5'd0,      // BMCR
    parameter [15:0] REG_DATA = 16'h1200   // AutoNegEnable=1, RestartAutoNeg=1
) (
    input  wire clk,   // 100 МГц
    input  wire rstn,  // тот же сброс, что держит PHY (reset_gen)

    output reg  mdc  = 1'b0,
    output reg  mdio = 1'b1
);

    // MDC = 100 МГц / 40 = 2.5 МГц — верхний предел по спецификации MDIO
    localparam integer MDC_HALF_PERIOD = 20;

    reg [5:0] mdc_cnt  = 0;
    reg       mdc_prev = 1'b0;

    always @(posedge clk) begin
        if (!rstn) begin
            mdc_cnt <= 0;
            mdc     <= 1'b0;
        end else if (mdc_cnt == MDC_HALF_PERIOD - 1) begin
            mdc_cnt <= 0;
            mdc     <= ~mdc;
        end else begin
            mdc_cnt <= mdc_cnt + 1'b1;
        end
    end

    // Кадр: преамбула(32×1) + ST(01) + OP(01=запись) + PHYAD(5) + REGAD(5) + TA(10) + DATA(16) = 64 бита
    localparam [63:0] FRAME = {32'hFFFFFFFF, 2'b01, 2'b01, PHY_ADDR, REG_ADDR, 2'b10, REG_DATA};

    reg [6:0] bit_idx = 0;   // 0..64 (64 = кадр отправлен, дальше не трогаем линию)

    always @(posedge clk) begin
        mdc_prev <= mdc;
        if (!rstn) begin
            bit_idx <= 0;
            mdio    <= 1'b1;
        end else if (bit_idx == 7'd0) begin
            // первый бит выставляем сразу по выходу из сброса, не дожидаясь
            // спада MDC — иначе он "задвоится" (спад ещё раз выставит тот же
            // FRAME[63]) и весь кадр после преамбулы съедет на одну позицию
            mdio    <= FRAME[63];
            bit_idx <= 1;
        end else if (bit_idx != 7'd64) begin
            // меняем MDIO на спаде MDC — PHY читает по фронту, так остаётся
            // запас (setup/hold) в половину периода, обычная практика MDIO
            if (mdc_prev && !mdc) begin
                mdio    <= FRAME[63 - bit_idx];
                bit_idx <= bit_idx + 1'b1;
            end
        end
    end

endmodule
