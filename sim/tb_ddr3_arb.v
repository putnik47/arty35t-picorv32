`timescale 1ps / 1ps
`ifndef TB_SEED
`define TB_SEED 1
`endif

// Тестбенч DDR3-тракта: ddr3_adapter (CPU-порт) + ddr3_dma (генератор
// трафика) -> ddr3_arbiter -> НАСТОЯЩИЙ MIG (mig_7series_0_mig_sim.v,
// SIM_BYPASS_INIT_CAL="FAST") -> модель Micron ddr3_model.sv (2Gb x16).
//
// CPU здесь не нужен: шину PicoRV32 изображает задача bus(), которая
// ведёт себя как ядро — держит mem_valid до такта, в котором увидит
// mem_ready, и снимает его только после этого фронта.
//
// Запуск: sim/run_ddr3_sim.ps1
module tb_ddr3_arb;

    // ---------------- такты ----------------
    reg clk100 = 0;  always #5000 clk100 = ~clk100;   // 100 МГц, домен CPU
    reg sys_clk = 0; always #3000 sys_clk = ~sys_clk; // 166.667 МГц -> MIG sys_clk_i
    reg ref_clk = 0; always #2500 ref_clk = ~ref_clk; // 200 МГц -> MIG clk_ref_i

    reg sys_rst_n = 0;
    reg resetn    = 0;
    initial begin
        #200_000;  sys_rst_n = 1;
        #50_000;   resetn    = 1;
    end

    // MIG app-интерфейс
    wire         ui_clk, ui_rst, calib;
    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en, app_wdf_end, app_wdf_wren, app_rd_data_end;
    wire         app_rd_data_valid, app_rdy, app_wdf_rdy;
    wire [127:0] app_wdf_data, app_rd_data;
    wire [15:0]  app_wdf_mask;

`ifndef REAL_MIG
    // ---------------- быстрая поведенческая модель MIG ----------------
    mig_ui_model #(.SEED(`TB_SEED)) u_mig (
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst), .init_calib_complete (calib),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end),
        .app_wdf_mask (app_wdf_mask), .app_wdf_wren (app_wdf_wren),
        .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy)
    );
`else
    // ---------------- DDR3 шина ----------------
    wire [15:0] ddr3_dq;
    wire [1:0]  ddr3_dqs_n, ddr3_dqs_p, ddr3_dm;
    wire [13:0] ddr3_addr;
    wire [2:0]  ddr3_ba;
    wire        ddr3_ras_n, ddr3_cas_n, ddr3_we_n, ddr3_reset_n;
    wire [0:0]  ddr3_ck_p, ddr3_ck_n, ddr3_cke, ddr3_cs_n, ddr3_odt;

    ddr3_model u_mem (
        .rst_n  (ddr3_reset_n), .ck (ddr3_ck_p), .ck_n (ddr3_ck_n),
        .cke    (ddr3_cke), .cs_n (ddr3_cs_n),
        .ras_n  (ddr3_ras_n), .cas_n (ddr3_cas_n), .we_n (ddr3_we_n),
        .dm_tdqs(ddr3_dm), .ba (ddr3_ba), .addr (ddr3_addr),
        .dq     (ddr3_dq), .dqs (ddr3_dqs_p), .dqs_n (ddr3_dqs_n),
        .tdqs_n (), .odt (ddr3_odt)
    );

    mig_7series_0 u_mig (
        .ddr3_dq (ddr3_dq), .ddr3_dqs_n (ddr3_dqs_n), .ddr3_dqs_p (ddr3_dqs_p),
        .ddr3_addr (ddr3_addr), .ddr3_ba (ddr3_ba), .ddr3_ras_n (ddr3_ras_n),
        .ddr3_cas_n (ddr3_cas_n), .ddr3_we_n (ddr3_we_n), .ddr3_reset_n (ddr3_reset_n),
        .ddr3_ck_p (ddr3_ck_p), .ddr3_ck_n (ddr3_ck_n), .ddr3_cke (ddr3_cke),
        .ddr3_cs_n (ddr3_cs_n), .ddr3_dm (ddr3_dm), .ddr3_odt (ddr3_odt),
        .sys_clk_i (sys_clk), .clk_ref_i (ref_clk),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end),
        .app_wdf_mask (app_wdf_mask), .app_wdf_wren (app_wdf_wren),
        .app_rd_data (app_rd_data), .app_rd_data_end (app_rd_data_end),
        .app_rd_data_valid (app_rd_data_valid), .app_rdy (app_rdy),
        .app_wdf_rdy (app_wdf_rdy),
        .app_sr_req (1'b0), .app_ref_req (1'b0), .app_zq_req (1'b0),
        .app_sr_active (), .app_ref_ack (), .app_zq_ack (),
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst),
        .init_calib_complete (calib), .device_temp (),
        .sys_rst (sys_rst_n)
    );
`endif

    // ---------------- DUT: арбитр + 2 мастера ----------------
    reg         mem_valid = 0;
    reg  [31:0] mem_addr  = 0, mem_wdata = 0;
    reg  [3:0]  mem_wstrb = 0;
    wire        ad_ready, dma_ready;
    wire [31:0] ad_rdata, dma_rdata;
    wire        mem_ready = ad_ready | dma_ready;
    wire [31:0] mem_rdata = ad_ready ? ad_rdata : dma_rdata;

    wire         c_inv, c_busy;
    wire [31:0]  c_hits, c_miss;
    wire [1:0]   rq_v, rq_r, rq_w, rs_v;
    wire [47:0]  rq_l;
    wire [255:0] rq_d;
    wire [31:0]  rq_m;
    wire [127:0] rs_d;

    ddr3_arbiter #(.NPORTS(2), .MAX_RD(32)) u_arb (
        .clk (ui_clk), .rst (ui_rst), .calib_done (calib),
        .req_valid (rq_v), .req_ready (rq_r), .req_write (rq_w),
        .req_line (rq_l), .req_wdata (rq_d), .req_wmask (rq_m),
        .rsp_valid (rs_v), .rsp_data (rs_d),
        .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en),
        .app_wdf_data (app_wdf_data), .app_wdf_end (app_wdf_end),
        .app_wdf_mask (app_wdf_mask), .app_wdf_wren (app_wdf_wren),
        .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid),
        .app_rdy (app_rdy), .app_wdf_rdy (app_wdf_rdy)
    );

    ddr3_adapter u_ad (
        .clk (clk100), .resetn (resetn),
        .mem_valid (mem_valid), .mem_addr (mem_addr), .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb), .mem_ready (ad_ready), .mem_rdata (ad_rdata),
        .inv_all (c_inv), .busy (c_busy), .hit_cnt (c_hits), .miss_cnt (c_miss),
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst),
        .p_valid (rq_v[0]), .p_ready (rq_r[0]), .p_write (rq_w[0]),
        .p_line (rq_l[23:0]), .p_wdata (rq_d[127:0]), .p_wmask (rq_m[15:0]),
        .p_rsp_valid (rs_v[0]), .p_rsp_data (rs_d)
    );

    ddr3_dma u_dma (
        .clk (clk100), .resetn (resetn),
        .mem_valid (mem_valid), .mem_addr (mem_addr), .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb), .mem_ready (dma_ready), .mem_rdata (dma_rdata),
        .hold (c_busy), .inv_all (c_inv), .c_hits (c_hits), .c_miss (c_miss),
        .ui_clk (ui_clk), .ui_clk_sync_rst (ui_rst),
        .p_valid (rq_v[1]), .p_ready (rq_r[1]), .p_write (rq_w[1]),
        .p_line (rq_l[47:24]), .p_wdata (rq_d[255:128]), .p_wmask (rq_m[31:16]),
        .p_rsp_valid (rs_v[1]), .p_rsp_data (rs_d)
    );

    // ---------------- шина «как у PicoRV32» ----------------
    integer bus_timeout;
    task bus_rw(input [31:0] a, input [31:0] d, input [3:0] s, output [31:0] r);
        begin : bus_wait_outer
            @(posedge clk100); #1;
            mem_valid = 1; mem_addr = a; mem_wdata = d; mem_wstrb = s;
            bus_timeout = 0;
            begin : bus_wait_blk
                forever begin
                    @(posedge clk100); #1;
                    if (mem_ready) disable bus_wait_blk;
                    bus_timeout = bus_timeout + 1;
                    if (bus_timeout > 20000) begin
                        $display("FATAL: bus timeout addr=%h", a);
                        $finish;
                    end
                end
            end
            r = mem_rdata;
            // как ядро: valid ещё высокий на фронте, где ready замечен
            @(posedge clk100); #1;
            mem_valid = 0; mem_wstrb = 0;
        end
    endtask

    reg [31:0] rd;
    task wr32(input [31:0] a, input [31:0] d); bus_rw(a, d, 4'hF, rd); endtask
    task wr8 (input [31:0] a, input [7:0] d);
        bus_rw({a[31:2], 2'b00}, {4{d}}, 4'b0001 << a[1:0], rd);
    endtask
    task rd32(input [31:0] a, output [31:0] r); bus_rw(a, 32'h0, 4'h0, r); endtask

    integer fails = 0;
    task chk(input [31:0] got, input [31:0] exp, input [8*24-1:0] what);
        if (got !== exp) begin
            $display("  FAIL %0s: got %h exp %h", what, got, exp);
            fails = fails + 1;
        end
    endtask

    localparam [31:0] DDR = 32'h1000_0000;
    localparam [31:0] DMA = 32'h0300_0000;

    function [31:0] pat(input [31:0] addr, input [31:0] seed);
        pat = seed ^ {addr[3:2], 6'h2A, addr[27:4]};
    endfunction

    task dma(input op, input [31:0] addr, input [31:0] len, input [31:0] seed,
             input [31:0] maxout);
        begin
            wr32(DMA + 32'h04, addr);
            wr32(DMA + 32'h08, len);
            wr32(DMA + 32'h0C, seed);
            wr32(DMA + 32'h10, maxout);
            wr32(DMA + 32'h00, {30'h0, op, 1'b1});
        end
    endtask
    task dma_wait; begin rd = 1; while (rd[0]) rd32(DMA, rd); end endtask
    reg [31:0] err, cyc, first;
    task dma_res; begin rd32(DMA+32'h14, err); rd32(DMA+32'h18, cyc); rd32(DMA+32'h1C, first); end endtask

    // счётчик реально выданных в MIG команд/прочитанных данных
    integer n_cmd = 0, n_rd = 0;
    always @(posedge ui_clk) begin
        if (app_en && app_rdy) n_cmd = n_cmd + 1;
        if (app_rd_data_valid) n_rd = n_rd + 1;
    end

    integer i, j, cpu_ops;
    reg [31:0] v, c1;

    initial begin
        $display("=== tb_ddr3_arb: ждём калибровку MIG ===");
        wait (calib === 1'b1);
        $display("t=%0t ns: init_calib_complete", $time/1000);
        wait (resetn);

        // ---- 1. CPU: слова и байтовая маска ----
        $display("--- 1. CPU word / byte ---");
        for (i = 0; i < 16; i = i + 1) wr32(DDR + i*4, 32'hA500_0000 + i);
        for (i = 0; i < 16; i = i + 1) begin rd32(DDR + i*4, v); chk(v, 32'hA500_0000 + i, "word"); end
        wr8(DDR + 1, 8'h11);
        rd32(DDR, v);     chk(v, 32'hA500_1100, "byte lane");
        rd32(DDR + 4, v); chk(v, 32'hA500_0001, "byte neighbour");

        // ---- 2. алиасинг адресов: шаги 16 Б .. 128 МБ ----
        $display("--- 2. address aliasing ---");
        wr32(DDR, 32'hCAFE_0000);
        for (i = 0; i < 24; i = i + 1) wr32(DDR + (32'd16 << i), 32'h5A5A_0000 + i);
        rd32(DDR, v); chk(v, 32'hCAFE_0000, "alias base");
        for (i = 0; i < 24; i = i + 1) begin
            rd32(DDR + (32'd16 << i), v);
            if (v !== 32'h5A5A_0000 + i) begin
                $display("  FAIL alias offset %h: got %h", 32'd16 << i, v); fails = fails + 1;
            end
        end

        // ---- 3. DMA FILL + CHECK с разной глубиной конвейера ----
        $display("--- 3. DMA FILL / CHECK, 256 пакетов = 4 КБ ---");
        dma(0, DDR + 32'h0010_0000, 256, 32'h1234_5678, 1); dma_wait; dma_res;
        $display("  FILL            : err=%0d cycles=%0d", err, cyc);
        for (j = 1; j <= 32; j = j * 2) begin
            dma(1, DDR + 32'h0010_0000, 256, 32'h1234_5678, j); dma_wait; dma_res;
            $display("  CHECK maxout=%2d : err=%0d cycles=%0d  (%0d.%02d байт/такт ui_clk)",
                     j, err, cyc, 4096/cyc, (4096*100/cyc)%100);
            chk(err, 0, "dma check err");
        end

        // ---- 4. CPU читает то, что записал DMA ----
        $display("--- 4. CPU <- DMA data ---");
        for (i = 0; i < 8; i = i + 1) begin
            rd32(DDR + 32'h0010_0000 + i*20, v);
            chk(v, pat(32'h0010_0000 + i*20, 32'h1234_5678), "cpu reads dma");
        end

        // ---- 5. DMA видит то, что испортил CPU ----
        $display("--- 5. DMA <- CPU data ---");
        wr8(DDR + 32'h0010_0123, 8'hEE);
        dma(1, DDR + 32'h0010_0000, 256, 32'h1234_5678, 32); dma_wait; dma_res;
        $display("  CHECK: err=%0d first=%h", err, first);
        chk(err, 1, "corrupt count");
        chk(first, DDR + 32'h0010_0120, "corrupt addr");

        // ---- 6. одновременная работа CPU и DMA ----
        $display("--- 6. CPU + DMA concurrently ---");
        dma(0, DDR + 32'h0020_0000, 1024, 32'h0BAD_F00D, 1); dma_wait;
        dma(1, DDR + 32'h0020_0000, 1024, 32'h0BAD_F00D, 32);
        cpu_ops = 0; rd = 1;
        while (rd[0]) begin
            wr32(DDR + 32'h0030_0000 + cpu_ops*4, cpu_ops ^ 32'h7777_0000);
            rd32(DDR + 32'h0030_0000 + cpu_ops*4, v);
            chk(v, cpu_ops ^ 32'h7777_0000, "cpu during dma");
            cpu_ops = cpu_ops + 1;
            rd32(DMA, rd);
        end
        dma_res;
        $display("  DMA CHECK 1024: err=%0d cycles=%0d; CPU успел %0d запись+чтение", err, cyc, cpu_ops);
        chk(err, 0, "dma during cpu");

        // ---- 7. мини-кэш CPU ----
        $display("--- 7. CPU cache ---");
        // 7a: строка в кэше, DMA перезаписывает память -> CPU видит новое
        for (i = 0; i < 16; i = i + 1) rd32(DDR + 32'h0020_0000 + i*4, v);   // закэшировали 4 строки
        dma(0, DDR + 32'h0020_0000, 64, 32'hC0FF_EE00, 1); dma_wait;
        for (i = 0; i < 16; i = i + 1) begin
            rd32(DDR + 32'h0020_0000 + i*4, v);
            chk(v, pat(32'h0020_0000 + i*4, 32'hC0FF_EE00), "cache vs dma");
        end
        // 7b: запись в закэшированную строку обновляет кэш и уходит в DDR3
        rd32(DDR + 32'h0020_0100, v);                     // в кэш
        c1 = v;
        wr8 (DDR + 32'h0020_0101, 8'h5E);
        rd32(DDR + 32'h0020_0100, v); chk(v, {c1[31:16], 8'h5E, c1[7:0]}, "write-hit cached");
        wr32(DMA, 32'h4);                                 // сбросить кэш программно
        rd32(DDR + 32'h0020_0100, v); chk(v, {c1[31:16], 8'h5E, c1[7:0]}, "write-through ddr");
        // 7c: счётчики: новая строка = 1 промах + 3 попадания
        rd32(DMA + 32'h20, err); rd32(DMA + 32'h24, cyc);
        for (i = 0; i < 4; i = i + 1) rd32(DDR + 32'h0040_0000 + i*4, v);
        rd32(DMA + 32'h20, v);     chk(v - err, 3, "hits +3");
        rd32(DMA + 32'h24, v);     chk(v - cyc, 1, "miss +1");
        // 7d: отложенная запись и сразу старт DMA — DMA обязан её увидеть
        dma(0, DDR + 32'h0050_0000, 64, 32'h1111_2222, 1); dma_wait;
        wr32(DMA + 32'h04, DDR + 32'h0050_0000); wr32(DMA + 32'h08, 64);
        wr32(DMA + 32'h0C, 32'h1111_2222);       wr32(DMA + 32'h10, 32);
`ifndef REAL_MIG
        // худший случай: MIG не берёт команды (как при refresh), слот арбитра
        // занят первой записью CPU, вторая запись CPU ждёт в порту 0 — и
        // round-robin отдал бы следующий ход DMA, если бы не hold
        force u_mig.app_rdy = 1'b0;
        fork begin repeat (60) @(posedge ui_clk); release u_mig.app_rdy; end join_none
`endif
        wr32(DDR + 32'h0060_0000, 32'h0);                 // запись 1: займёт слот
        wr8 (DDR + 32'h0050_0007, 8'h00);                 // запись 2: в ПЕРВЫЙ пакет DMA
        wr32(DMA, 32'h3);                                 // CHECK, сразу после записи (с hold — ждёт)
        dma_wait; dma_res;
        $display("  posted write -> DMA CHECK: err=%0d first=%h", err, first);
        chk(err, 1, "posted vs dma"); chk(first, DDR + 32'h0050_0000, "posted addr");

        $display("MIG: команд=%0d, пакетов чтения=%0d", n_cmd, n_rd);
        if (fails == 0) $display("=== TEST PASSED ===");
        else            $display("=== TEST FAILED: %0d ошибок ===", fails);
        $finish;
    end

    initial begin
        #(64'd3_000_000_000);  // 3 мс симуляции — страховка (литерал > 32 бит!)
        $display("FATAL: global timeout"); $finish;
    end

endmodule
