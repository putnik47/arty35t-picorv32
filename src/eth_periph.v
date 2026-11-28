`timescale 1ns / 1ps

// Ethernet как memory-mapped периферия для PicoRV32 (этап 5). Софт пишет
// произвольный кадр в TX_BUF и триггерит отправку через TX_CTRL; принятый
// кадр (если валиден по FCS) появляется в RX_BUF, сигнал — в RX_STATUS,
// подтверждение приёма — запись в RX_STATUS (ACK).
//
// PicoRV32 всегда выставляет mem_addr словно-выровненным (биты[1:0]=00) —
// это подтверждено чтением picorv32.v (mem_la_addr = {reg_op1[31:2],2'b00}),
// а для sb/sh байт/полуслово реплицируется во все лейны mem_wdata, и нужный
// лейн выбирается через mem_wstrb. Поэтому TX_BUF/RX_BUF — словные RAM
// (64 слова = 256 байт), а не байт-адресуемые массивы.
//
// Карта адресов внутри окна 0x0210_0000..0x0210_03FF (1 КБ):
//   0x000-0x0FF  TX_BUF   (64 слова, CPU пишет/читает как обычную память)
//   0x100        TX_CTRL  write: wdata[7:0]=длина кадра + триггер отправки
//                         read:  [0]=busy (нельзя трогать TX_BUF/TX_CTRL, пока 1)
//   0x200-0x2FF  RX_BUF   (64 слова, заполняется приёмником)
//   0x300        RX_STATUS write: (любое значение) = ACK, разрешает приём следующего кадра
//                          read:  [0]=valid, [15:8]=длина принятого кадра в байтах
//
// Буферизация RX одинарная: пока software не подтвердит (ACK) предыдущий
// кадр, новые кадры просто отбрасываются mii_rx (см. комментарии там).
// ARP-ответчик остаётся автономным в mii_tx/mii_rx — не завязан на CPU.
module eth_periph (
    input  wire        CLK100MHZ,

    input  wire        mem_valid,
    input  wire [31:0] mem_addr,
    input  wire [31:0] mem_wdata,
    input  wire [3:0]  mem_wstrb,
    output wire        mem_ready,
    output wire [31:0] mem_rdata,

    output wire        eth_ref_clk,
    output wire        eth_rstn,
    input  wire        eth_rx_clk,
    input  wire        eth_rx_dv,
    input  wire [3:0]  eth_rxd,
    input  wire        eth_tx_clk,
    output wire        eth_tx_en,
    output wire [3:0]  eth_txd,

    output wire        eth_mdc,
    output wire        eth_mdio
);

    localparam [31:0] ETH_BASE = 32'h0210_0000;

    wire       eth_sel      = mem_valid && (mem_addr[31:10] == ETH_BASE[31:10]);
    wire [1:0] region       = mem_addr[9:8];
    wire       txbuf_sel    = eth_sel && (region == 2'b00);
    wire       txctrl_sel   = eth_sel && (region == 2'b01);
    wire       rxbuf_sel    = eth_sel && (region == 2'b10);
    wire       rxstatus_sel = eth_sel && (region == 2'b11);

    // ---------------------------------------------------------------
    // Тактирование/сброс PHY (перенесено из eth_top.v без изменений)
    // ---------------------------------------------------------------
    wire clk25m, mmcm_locked;
    clk_25m_gen u_clk25 (
        .clk_in100 (CLK100MHZ),
        .clk_out25 (clk25m),
        .locked    (mmcm_locked)
    );
    assign eth_ref_clk = clk25m;

    wire phy_rstn;
    reset_gen u_rst (
        .clk       (CLK100MHZ),
        .locked_in (mmcm_locked),
        .rstn_out  (phy_rstn)
    );
    assign eth_rstn = phy_rstn;

    // Перезапуск auto-negotiation через MDIO сразу после снятия сброса PHY
    // (см. mdio_ctrl.v) — иначе линк может застрять в half duplex, из-за
    // чего PHY зеркалит наш собственный TX обратно на RX.
    mdio_ctrl u_mdio (
        .clk  (CLK100MHZ),
        .rstn (phy_rstn),
        .mdc  (eth_mdc),
        .mdio (eth_mdio)
    );

    // ---------------------------------------------------------------
    // TX_BUF: 64x32 LUTRAM, запись от CPU (sys_clk), асинхронное чтение
    // и байтовая выборка для mii_tx (домен eth_tx_clk) — чтение памяти само
    // по себе не тактируется, гонки исключены протоколом busy/triggер.
    // ---------------------------------------------------------------
    reg [31:0] tx_buf [0:63];
    wire [5:0] txbuf_widx = mem_addr[7:2];

    always @(posedge CLK100MHZ) begin
        if (txbuf_sel && mem_wstrb[0]) tx_buf[txbuf_widx][ 7: 0] <= mem_wdata[ 7: 0];
        if (txbuf_sel && mem_wstrb[1]) tx_buf[txbuf_widx][15: 8] <= mem_wdata[15: 8];
        if (txbuf_sel && mem_wstrb[2]) tx_buf[txbuf_widx][23:16] <= mem_wdata[23:16];
        if (txbuf_sel && mem_wstrb[3]) tx_buf[txbuf_widx][31:24] <= mem_wdata[31:24];
    end

    wire [31:0] txbuf_rdata_cpu = tx_buf[txbuf_widx];

    wire [7:0]  tx_buf_raddr;  // байтовый индекс от mii_tx
    wire [31:0] tx_word_at_raddr = tx_buf[tx_buf_raddr[7:2]];
    wire [7:0]  tx_buf_rdata = tx_word_at_raddr[8*tx_buf_raddr[1:0] +: 8];

    // ---------------------------------------------------------------
    // TX_CTRL
    // ---------------------------------------------------------------
    reg [7:0] sw_tx_len_reg    = 8'h0;
    reg       sw_tx_req_toggle = 1'b0;

    always @(posedge CLK100MHZ) begin
        if (txctrl_sel && |mem_wstrb) begin
            sw_tx_len_reg    <= mem_wdata[7:0];
            sw_tx_req_toggle <= ~sw_tx_req_toggle;
        end
    end

    wire sw_tx_busy;  // из mii_tx, домен eth_tx_clk
    reg  tx_busy_ff1 = 1'b0, tx_busy_ff2 = 1'b0;
    always @(posedge CLK100MHZ) begin
        tx_busy_ff1 <= sw_tx_busy;
        tx_busy_ff2 <= tx_busy_ff1;
    end

    wire [31:0] txctrl_rdata = {31'h0, tx_busy_ff2};

    // ---------------------------------------------------------------
    // RX_BUF: 64x32, запись от mii_rx (домен eth_rx_clk) байт-за-байтом,
    // чтение CPU асинхронное словами.
    // ---------------------------------------------------------------
    reg [31:0] rx_buf [0:63];
    wire [7:0] rx_buf_waddr, rx_buf_wdata;
    wire       rx_buf_we;

    always @(posedge eth_rx_clk) begin
        if (rx_buf_we) begin
            case (rx_buf_waddr[1:0])
                2'd0: rx_buf[rx_buf_waddr[7:2]][ 7: 0] <= rx_buf_wdata;
                2'd1: rx_buf[rx_buf_waddr[7:2]][15: 8] <= rx_buf_wdata;
                2'd2: rx_buf[rx_buf_waddr[7:2]][23:16] <= rx_buf_wdata;
                2'd3: rx_buf[rx_buf_waddr[7:2]][31:24] <= rx_buf_wdata;
            endcase
        end
    end

    wire [31:0] rxbuf_rdata_cpu = rx_buf[mem_addr[7:2]];

    // ---------------------------------------------------------------
    // RX_STATUS
    // ---------------------------------------------------------------
    wire       rx_valid_raw;
    wire [7:0] rx_len_raw;

    reg rx_valid_ff1 = 1'b0, rx_valid_ff2 = 1'b0;
    always @(posedge CLK100MHZ) begin
        rx_valid_ff1 <= rx_valid_raw;
        rx_valid_ff2 <= rx_valid_ff1;
    end

    // rx_len квазистатичен (защёлкивается одновременно с rx_valid и держится
    // до ACK) — тот же приём, что для ARP sha/spa: безопасно читать сразу
    // после того, как синхронизированный rx_valid стал 1.
    reg [7:0] rx_len_ff1 = 8'h0, rx_len_ff2 = 8'h0;
    always @(posedge CLK100MHZ) begin
        rx_len_ff1 <= rx_len_raw;
        rx_len_ff2 <= rx_len_ff1;
    end

    reg rx_ack_toggle = 1'b0;
    always @(posedge CLK100MHZ) begin
        if (rxstatus_sel && |mem_wstrb) rx_ack_toggle <= ~rx_ack_toggle;
    end

    // Диагностический счётчик (временный): считает каждое обнаружение
    // валидного по FCS кадра в mii_rx, независимо от ACK. Не квазистатичен
    // (меняется в любой момент) — просто 2FF без гарантии от "разрыва"
    // нескольких бит разом, но для приблизительной диагностики достаточно.
    wire [7:0] cap_count_raw;
    reg  [7:0] cap_count_ff1 = 8'h0, cap_count_ff2 = 8'h0;
    always @(posedge CLK100MHZ) begin
        cap_count_ff1 <= cap_count_raw;
        cap_count_ff2 <= cap_count_ff1;
    end

    wire [31:0] rxstatus_rdata = {8'h0, cap_count_ff2, rx_len_ff2, 7'h0, rx_valid_ff2};

    // ---------------------------------------------------------------
    // Шина: все под-регионы отвечают в тот же такт (без wait-состояний) —
    // TX_BUF/RX_BUF это LUTRAM с асинхронным чтением, TX_CTRL/RX_STATUS —
    // простые регистры. Тот же приём, что simpleuart_reg_div в picosoc.v.
    // ---------------------------------------------------------------
    assign mem_ready = eth_sel;
    assign mem_rdata = txbuf_sel    ? txbuf_rdata_cpu :
                        txctrl_sel   ? txctrl_rdata    :
                        rxbuf_sel    ? rxbuf_rdata_cpu :
                        rxstatus_sel ? rxstatus_rdata  : 32'h0;

    // ---------------------------------------------------------------
    // MII TX/RX
    // ---------------------------------------------------------------
    wire        arp_req_toggle_w;
    wire [47:0] arp_sha_w;
    wire [31:0] arp_spa_w;

    mii_rx u_mii_rx (
        .eth_rx_clk (eth_rx_clk),
        .eth_rx_dv  (eth_rx_dv),
        .eth_rxd    (eth_rxd),
        .frame_led  (),
        .udp_led    (),

        .arp_req_toggle (arp_req_toggle_w),
        .arp_req_sha    (arp_sha_w),
        .arp_req_spa    (arp_spa_w),

        .rx_buf_waddr (rx_buf_waddr),
        .rx_buf_wdata (rx_buf_wdata),
        .rx_buf_we    (rx_buf_we),
        .rx_valid     (rx_valid_raw),
        .rx_len       (rx_len_raw),
        .rx_ack_toggle(rx_ack_toggle),
        .cap_count    (cap_count_raw)
    );

    mii_tx u_mii_tx (
        .sys_clk    (CLK100MHZ),
        .eth_tx_clk (eth_tx_clk),

        .arp_req_toggle (arp_req_toggle_w),
        .arp_req_sha    (arp_sha_w),
        .arp_req_spa    (arp_spa_w),

        .sw_tx_req_toggle (sw_tx_req_toggle),
        .sw_tx_len        (sw_tx_len_reg),
        .tx_buf_raddr     (tx_buf_raddr),
        .tx_buf_rdata     (tx_buf_rdata),
        .sw_tx_busy       (sw_tx_busy),

        .eth_tx_en (eth_tx_en),
        .eth_txd   (eth_txd)
    );

endmodule
