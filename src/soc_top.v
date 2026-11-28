`timescale 1ns / 1ps

// Минимальный SoC на той же плате Arty A7-35T: PicoRV32 (RV32I, без
// mul/div/irq/compressed — не нужны для первого bring-up) + 2 КБ BRAM +
// один memory-mapped GPIO-регистр на led[3:0] + UART (simpleuart.v из того
// же проекта PicoRV32) на USB-UART мосте платы.
//
// firmware.hex, зашитый в память при синтезе (FIRMWARE_FILE), — это
// НЕ пользовательская прошивка, а маленький постоянный UART-загрузчик
// (0x000-0x0FF), который после сброса ждёт по UART 2 байта длины и сами
// байты, кладёт их по адресу 0x100 и прыгает туда. Это позволяет менять
// пользовательскую прошивку без пересборки битстрима — только
// build_firmware.ps1 + upload_firmware.ps1. Пересборка bitstream нужна
// только если меняется сам загрузчик или RTL.
//
// Шина памяти — нативный интерфейс PicoRV32 (valid/ready + addr/wdata/
// wstrb/rdata), разведение 1-в-1 повторяет официальный пример picosoc.v:
// ready регистрируется на такт позже valid (совпадает с задержкой чтения
// BRAM), поэтому CPU видит ready ровно тогда, когда rdata уже валиден.
module soc_top #(
    parameter FIRMWARE_FILE = "firmware.hex"
) (
    input  wire       CLK100MHZ,
    input  wire       ck_rst,   // кнопка сброса платы, активна в 0 (тактирование DDR3)
    output wire [3:0] led,

    // USB-UART (тот же микро-USB, что и JTAG). Имена — с точки зрения
    // FTDI/схемы платы: uart_rxd_out — это TX-выход самой FPGA,
    // uart_txd_in — RX-вход FPGA. Легко перепутать направление.
    output wire        uart_rxd_out,
    input  wire        uart_txd_in,

    // Ethernet PHY (MII) — как в arty35t-eth
    output wire        eth_ref_clk,
    output wire        eth_rstn,
    input  wire        eth_rx_clk,
    input  wire        eth_rx_dv,
    input  wire [3:0]  eth_rxd,
    input  wire        eth_tx_clk,
    output wire        eth_tx_en,
    output wire [3:0]  eth_txd,

    output wire        eth_mdc,
    output wire        eth_mdio,

    // DDR3 (MIG, mig_7series_0 — см. arty35t-ddr3/ip/mig.prj)
    inout  wire [15:0] ddr3_dq,
    inout  wire [1:0]  ddr3_dqs_n,
    inout  wire [1:0]  ddr3_dqs_p,
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire        ddr3_ras_n,
    output wire        ddr3_cas_n,
    output wire        ddr3_we_n,
    output wire        ddr3_reset_n,
    output wire [0:0]  ddr3_ck_p,
    output wire [0:0]  ddr3_ck_n,
    output wire [0:0]  ddr3_cke,
    output wire [0:0]  ddr3_cs_n,
    output wire [1:0]  ddr3_dm,
    output wire [0:0]  ddr3_odt
);

    // 32 КБ: 0x0000-0x00FF загрузчик, 0x0100-0x77FF пользовательская прошивка,
    // 0x7800-0x7FFF — стек (2 КБ, растёт вниз от STACKADDR; см. link_app.ld)
    localparam integer MEM_WORDS      = 8192;
    localparam         RAM_ZERO_WAIT  = 1;     // BRAM без такта ожидания (look-ahead, см. soc_ram.v)
    localparam [31:0]  STACKADDR      = 4 * MEM_WORDS;
    localparam [31:0]  PROGADDR_RESET = 32'h0000_0000;
    localparam [31:0]  GPIO_ADDR      = 32'h0200_0000;
    localparam [31:0]  UART_DIV_ADDR  = 32'h0200_0004;
    localparam [31:0]  UART_DAT_ADDR  = 32'h0200_0008;

    // ---------------------------------------------------------------
    // Сброс: держим resetn в 0 несколько тактов после конфигурации FPGA
    // ---------------------------------------------------------------
    reg [3:0] rst_cnt = 0;
    reg       resetn  = 1'b0;
    always @(posedge CLK100MHZ) begin
        if (rst_cnt != 4'hF) begin
            rst_cnt <= rst_cnt + 1'b1;
            resetn  <= 1'b0;
        end else begin
            resetn <= 1'b1;
        end
    end

    // ---------------------------------------------------------------
    // Шина PicoRV32 <-> память/периферия
    // ---------------------------------------------------------------
    wire        mem_valid;
    wire        mem_instr;
    wire        mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [3:0]  mem_wstrb;
    wire [31:0] mem_rdata;

    wire        mem_la_read;
    wire [31:0] mem_la_addr;
    wire        ram_ready;
    wire [31:0] ram_rdata;

    soc_ram #(
        .WORDS     (MEM_WORDS),
        .INIT_FILE (FIRMWARE_FILE),
        .ZERO_WAIT (RAM_ZERO_WAIT)
    ) u_ram (
        .clk           (CLK100MHZ),
        .mem_valid     (mem_valid),
        .mem_ready_any (mem_ready),
        .mem_addr      (mem_addr),
        .mem_wdata     (mem_wdata),
        .mem_wstrb     (mem_wstrb),
        .mem_la_read   (mem_la_read),
        .mem_la_addr   (mem_la_addr),
        .ready         (ram_ready),
        .rdata         (ram_rdata)
    );

    // GPIO: один регистр по адресу 0x0200_0000, младшие 4 бита -> led
    wire        gpio_sel   = mem_valid && (mem_addr == GPIO_ADDR);
    reg         gpio_ready = 1'b0;
    reg  [31:0] gpio_reg   = 32'h0;

    always @(posedge CLK100MHZ) begin
        gpio_ready <= gpio_sel && !mem_ready;
        if (gpio_sel && !mem_ready) begin
            if (mem_wstrb[0]) gpio_reg[ 7: 0] <= mem_wdata[ 7: 0];
            if (mem_wstrb[1]) gpio_reg[15: 8] <= mem_wdata[15: 8];
            if (mem_wstrb[2]) gpio_reg[23:16] <= mem_wdata[23:16];
            if (mem_wstrb[3]) gpio_reg[31:24] <= mem_wdata[31:24];
        end
    end

    assign led = gpio_reg[3:0];

    // UART: те же адреса и та же схема wait/ready, что в официальном
    // примере picosoc.v — reg_div (без wait-состояний), reg_dat (шина
    // стоит на паузе, пока идёт передача предыдущего байта).
    wire        uart_div_sel = mem_valid && (mem_addr == UART_DIV_ADDR);
    wire [31:0] uart_div_do;

    wire        uart_dat_sel  = mem_valid && (mem_addr == UART_DAT_ADDR);
    wire [31:0] uart_dat_do;
    wire        uart_dat_wait;

    simpleuart #(
        .DEFAULT_DIV(868)  // 100 МГц / 115200 бод
    ) u_uart (
        .clk         (CLK100MHZ),
        .resetn      (resetn),
        .ser_tx      (uart_rxd_out),
        .ser_rx      (uart_txd_in),
        .reg_div_we  (uart_div_sel ? mem_wstrb : 4'b0),
        .reg_div_di  (mem_wdata),
        .reg_div_do  (uart_div_do),
        .reg_dat_we  (uart_dat_sel ? mem_wstrb[0] : 1'b0),
        .reg_dat_re  (uart_dat_sel && !mem_wstrb),
        .reg_dat_di  (mem_wdata),
        .reg_dat_do  (uart_dat_do),
        .reg_dat_wait(uart_dat_wait)
    );

    // Ethernet (этап 5): вся адресация/CDC/буферы внутри eth_periph.v
    wire        eth_mem_ready;
    wire [31:0] eth_mem_rdata;

    eth_periph u_eth (
        .CLK100MHZ (CLK100MHZ),

        .mem_valid (mem_valid),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb),
        .mem_ready (eth_mem_ready),
        .mem_rdata (eth_mem_rdata),

        .eth_ref_clk (eth_ref_clk),
        .eth_rstn    (eth_rstn),
        .eth_rx_clk  (eth_rx_clk),
        .eth_rx_dv   (eth_rx_dv),
        .eth_rxd     (eth_rxd),
        .eth_tx_clk  (eth_tx_clk),
        .eth_tx_en   (eth_tx_en),
        .eth_txd     (eth_txd),

        .eth_mdc  (eth_mdc),
        .eth_mdio (eth_mdio)
    );

    // ---------------------------------------------------------------
    // DDR3: тактирование (166.667/200 МГц из 100 МГц, MIG сконфигурирован
    // с "System Clock: No Buffer" — ждёт уже забуференный клок снаружи,
    // не сырой вход с ножки), сброс, сам MIG (native-интерфейс, без
    // example_top/traffic_gen — это только для отдельного bring-up теста
    // в arty35t-ddr3) и адаптер шины (см. ddr3_adapter.v).
    // ---------------------------------------------------------------
    wire clk_sys_unbuf, clk_ref_unbuf, clk_fb_unbuf, clk_fb;
    wire mmcm_locked;
    wire ddr3_sys_clk_i, ddr3_clk_ref_i;

    MMCME2_BASE #(
        .CLKIN1_PERIOD    (10.0),
        .CLKFBOUT_MULT_F  (10.0),
        .DIVCLK_DIVIDE    (1),
        .CLKOUT0_DIVIDE_F (6.0),
        .CLKOUT1_DIVIDE   (5),
        .STARTUP_WAIT     ("FALSE")
    ) u_ddr3_mmcm (
        .CLKIN1   (CLK100MHZ),
        .CLKFBIN  (clk_fb),
        .CLKFBOUT (clk_fb_unbuf),
        .CLKOUT0  (clk_sys_unbuf),
        .CLKOUT1  (clk_ref_unbuf),
        .CLKOUT2  (), .CLKOUT3 (), .CLKOUT4 (), .CLKOUT5 (), .CLKOUT6 (),
        .LOCKED   (mmcm_locked),
        .PWRDWN   (1'b0),
        .RST      (!ck_rst)
    );

    BUFG u_ddr3_bufg_fb  (.I(clk_fb_unbuf),  .O(clk_fb));
    BUFG u_ddr3_bufg_sys (.I(clk_sys_unbuf), .O(ddr3_sys_clk_i));
    BUFG u_ddr3_bufg_ref (.I(clk_ref_unbuf), .O(ddr3_clk_ref_i));

    wire ddr3_sys_rst_n;
    reset_gen #(.HOLD_CYCLES(1_050_000)) u_ddr3_rst (
        .clk       (CLK100MHZ),
        .locked_in (mmcm_locked),
        .rstn_out  (ddr3_sys_rst_n)
    );

    wire         ddr3_ui_clk;
    wire         ddr3_ui_clk_sync_rst;
    wire         ddr3_init_calib_complete;
    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en;
    wire [127:0] app_wdf_data;
    wire         app_wdf_end;
    wire [15:0]  app_wdf_mask;
    wire         app_wdf_wren;
    wire [127:0] app_rd_data;
    wire         app_rd_data_end;
    wire         app_rd_data_valid;
    wire         app_rdy;
    wire         app_wdf_rdy;

    mig_7series_0 u_ddr3 (
        .ddr3_dq      (ddr3_dq),
        .ddr3_dqs_n   (ddr3_dqs_n),
        .ddr3_dqs_p   (ddr3_dqs_p),
        .ddr3_addr    (ddr3_addr),
        .ddr3_ba      (ddr3_ba),
        .ddr3_ras_n   (ddr3_ras_n),
        .ddr3_cas_n   (ddr3_cas_n),
        .ddr3_we_n    (ddr3_we_n),
        .ddr3_reset_n (ddr3_reset_n),
        .ddr3_ck_p    (ddr3_ck_p),
        .ddr3_ck_n    (ddr3_ck_n),
        .ddr3_cke     (ddr3_cke),
        .ddr3_cs_n    (ddr3_cs_n),
        .ddr3_dm      (ddr3_dm),
        .ddr3_odt     (ddr3_odt),

        .sys_clk_i (ddr3_sys_clk_i),
        .clk_ref_i (ddr3_clk_ref_i),

        .app_addr          (app_addr),
        .app_cmd           (app_cmd),
        .app_en            (app_en),
        .app_wdf_data      (app_wdf_data),
        .app_wdf_end       (app_wdf_end),
        .app_wdf_mask      (app_wdf_mask),
        .app_wdf_wren      (app_wdf_wren),
        .app_rd_data       (app_rd_data),
        .app_rd_data_end   (app_rd_data_end),
        .app_rd_data_valid (app_rd_data_valid),
        .app_rdy           (app_rdy),
        .app_wdf_rdy       (app_wdf_rdy),
        .app_sr_req        (1'b0),
        .app_ref_req       (1'b0),
        .app_zq_req        (1'b0),
        .app_sr_active     (),
        .app_ref_ack       (),
        .app_zq_ack        (),

        .ui_clk              (ddr3_ui_clk),
        .ui_clk_sync_rst     (ddr3_ui_clk_sync_rst),
        .init_calib_complete (ddr3_init_calib_complete),
        .device_temp         (),

        .sys_rst (ddr3_sys_rst_n)
    );

    // ---------------------------------------------------------------
    // Доступ к DDR3: два мастера через ddr3_arbiter (идеи HSSDRC —
    // round-robin, конвейер команд, tag-FIFO вместо chid):
    //   порт 0 — CPU (ddr3_adapter с кэшем 4 КБ, окно 0x1000_0000, 256 МБ)
    //   порт 1 — генератор трафика ddr3_dma (регистры 0x0300_0000)
    // ---------------------------------------------------------------
    wire [1:0]   arb_req_valid, arb_req_ready, arb_req_write, arb_rsp_valid;
    wire [47:0]  arb_req_line;
    wire [255:0] arb_req_wdata;
    wire [31:0]  arb_req_wmask;
    wire [127:0] arb_rsp_data;

    ddr3_arbiter #(.NPORTS(2), .MAX_RD(32)) u_ddr3_arb (
        .clk        (ddr3_ui_clk),
        .rst        (ddr3_ui_clk_sync_rst),
        .calib_done (ddr3_init_calib_complete),

        .req_valid (arb_req_valid),
        .req_ready (arb_req_ready),
        .req_write (arb_req_write),
        .req_line  (arb_req_line),
        .req_wdata (arb_req_wdata),
        .req_wmask (arb_req_wmask),
        .rsp_valid (arb_rsp_valid),
        .rsp_data  (arb_rsp_data),

        .app_addr          (app_addr),
        .app_cmd           (app_cmd),
        .app_en            (app_en),
        .app_wdf_data      (app_wdf_data),
        .app_wdf_end       (app_wdf_end),
        .app_wdf_mask      (app_wdf_mask),
        .app_wdf_wren      (app_wdf_wren),
        .app_rd_data       (app_rd_data),
        .app_rd_data_valid (app_rd_data_valid),
        .app_rdy           (app_rdy),
        .app_wdf_rdy       (app_wdf_rdy)
    );

    // мини-кэш CPU внутри ddr3_adapter; ddr3_dma сбрасывает его (inv_all)
    // и не стартует, пока отложенная запись CPU в пути (busy)
    wire        cache_inv, ddr3_cpu_busy;
    wire [31:0] cache_hits, cache_miss;

    wire        ddr3_mem_ready;
    wire [31:0] ddr3_mem_rdata;

    ddr3_adapter u_ddr3_adapter (
        .clk    (CLK100MHZ),
        .resetn (resetn),

        .mem_valid (mem_valid),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb),
        .mem_ready (ddr3_mem_ready),
        .mem_rdata (ddr3_mem_rdata),

        .inv_all  (cache_inv),
        .busy     (ddr3_cpu_busy),
        .hit_cnt  (cache_hits),
        .miss_cnt (cache_miss),

        .ui_clk          (ddr3_ui_clk),
        .ui_clk_sync_rst (ddr3_ui_clk_sync_rst),

        .p_valid     (arb_req_valid[0]),
        .p_ready     (arb_req_ready[0]),
        .p_write     (arb_req_write[0]),
        .p_line      (arb_req_line[23:0]),
        .p_wdata     (arb_req_wdata[127:0]),
        .p_wmask     (arb_req_wmask[15:0]),
        .p_rsp_valid (arb_rsp_valid[0]),
        .p_rsp_data  (arb_rsp_data)
    );

    wire        dma_mem_ready;
    wire [31:0] dma_mem_rdata;

    ddr3_dma u_ddr3_dma (
        .clk    (CLK100MHZ),
        .resetn (resetn),

        .mem_valid (mem_valid),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb),
        .mem_ready (dma_mem_ready),
        .mem_rdata (dma_mem_rdata),

        .hold    (ddr3_cpu_busy),
        .inv_all (cache_inv),
        .c_hits  (cache_hits),
        .c_miss  (cache_miss),

        .ui_clk          (ddr3_ui_clk),
        .ui_clk_sync_rst (ddr3_ui_clk_sync_rst),

        .p_valid     (arb_req_valid[1]),
        .p_ready     (arb_req_ready[1]),
        .p_write     (arb_req_write[1]),
        .p_line      (arb_req_line[47:24]),
        .p_wdata     (arb_req_wdata[255:128]),
        .p_wmask     (arb_req_wmask[31:16]),
        .p_rsp_valid (arb_rsp_valid[1]),
        .p_rsp_data  (arb_rsp_data)
    );

    assign mem_ready = ram_ready || gpio_ready || uart_div_sel ||
                        (uart_dat_sel && !uart_dat_wait) || eth_mem_ready ||
                        ddr3_mem_ready || dma_mem_ready;
    assign mem_rdata = ram_ready   ? ram_rdata  :
                        gpio_ready ? gpio_reg   :
                        uart_div_sel ? uart_div_do :
                        uart_dat_sel ? uart_dat_do :
                        eth_mem_ready ? eth_mem_rdata :
                        ddr3_mem_ready ? ddr3_mem_rdata :
                        dma_mem_ready  ? dma_mem_rdata  : 32'h0;

    picorv32 #(
        .STACKADDR      (STACKADDR),
        .PROGADDR_RESET (PROGADDR_RESET),
        // быстрые опции: умножение на DSP, аппаратное деление, сдвиг за 1 такт
        .ENABLE_MUL     (0),
        .ENABLE_FAST_MUL(1),
        .ENABLE_DIV     (1),
        .ENABLE_IRQ     (0),
        .COMPRESSED_ISA (0),
        .BARREL_SHIFTER (1)
    ) u_cpu (
        .clk      (CLK100MHZ),
        .resetn   (resetn),
        .mem_valid(mem_valid),
        .mem_instr(mem_instr),
        .mem_ready(mem_ready),
        .mem_addr (mem_addr),
        .mem_wdata(mem_wdata),
        .mem_wstrb(mem_wstrb),
        .mem_rdata(mem_rdata),
        .mem_la_read (mem_la_read),
        .mem_la_write(),
        .mem_la_addr (mem_la_addr),
        .mem_la_wdata(),
        .mem_la_wstrb(),
        .irq      (32'h0)
    );

endmodule
