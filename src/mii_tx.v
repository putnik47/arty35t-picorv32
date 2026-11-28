`timescale 1ns / 1ps

// Раз в TX_PERIOD_CYCLES тактов sys_clk собирает и передаёт по MII один
// широковещательный UDP-кадр (Ethernet/IPv4/UDP), считая CRC32 (FCS) на лету
// ниббл за нибблом. Dst MAC/IP — broadcast, поэтому кадр виден любому
// слушателю без ARP и без совпадения подсети с PC.
//
// Заголовок IPv4 у нас полностью статичен (адреса/ID не меняются между
// кадрами), поэтому его checksum посчитан заранее и зашит константой 0x790B
// — общий калькулятор появится, когда поля станут динамическими (RX/ответчик).
//
// Этап 4: этот же модуль умеет второй тип кадра — ARP-ответ, запускаемый
// событием arp_req_toggle от mii_rx (toggle-CDC из домена eth_rx_clk).
//
// Этап 5 (PicoRV32-периферия): третий тип кадра — произвольный, из внешнего
// буфера (tx_buf_rdata/tx_buf_raddr), который софт наполняет через
// memory-mapped запись. Длина берётся из sw_tx_len, защёлкнутого в момент
// старта. ARP-ответ приоритетнее и heartbeat, и sw-tx, если совпали в один
// такт — совпадение маловероятное, но приоритет нужно было явно выбрать.
module mii_tx #(
    parameter integer TX_PERIOD_CYCLES = 100_000_000  // ~1 c при sys_clk = 100 МГц
) (
    input  wire       sys_clk,     // домен периода передачи (100 МГц)
    input  wire       eth_tx_clk,  // домен MII TX, от PHY (25 МГц)

    input  wire        arp_req_toggle,  // из mii_rx, домен eth_rx_clk — синхронизируем сами
    input  wire [47:0] arp_req_sha,     // MAC, кому отвечать (стабилен до следующего toggle)
    input  wire [31:0] arp_req_spa,     // IP, кому отвечать

    // Программная передача: буфер снаружи (LUTRAM с асинхронным чтением),
    // мы только адресуем его и защёлкиваем длину/триггер.
    input  wire        sw_tx_req_toggle,  // домен sys_clk — синхронизируем сами
    input  wire [7:0]  sw_tx_len,         // длина кадра в байтах (1..255), стабильна до triggера
    output wire [7:0]  tx_buf_raddr,
    input  wire [7:0]  tx_buf_rdata,
    output reg         sw_tx_busy,        // домен eth_tx_clk; верхний уровень сам синхронизирует в sys_clk

    output reg         eth_tx_en,
    output reg  [3:0]  eth_txd
);

    // ---------------------------------------------------------------
    // Периодический запуск heartbeat-передачи (домен sys_clk)
    // ---------------------------------------------------------------
    reg [26:0] period_cnt = 0;
    reg        req_toggle = 1'b0;

    always @(posedge sys_clk) begin
        if (period_cnt == TX_PERIOD_CYCLES - 1) begin
            period_cnt <= 0;
            req_toggle <= ~req_toggle;
        end else begin
            period_cnt <= period_cnt + 1'b1;
        end
    end

    // Toggle-синхронизатор в домен eth_tx_clk: 2 ступени против метастабильности
    // + одна для детектирования фронта -> однотактовый импульс запуска.
    reg req_ff1 = 1'b0, req_ff2 = 1'b0, req_ff2_d = 1'b0;
    always @(posedge eth_tx_clk) begin
        req_ff1   <= req_toggle;
        req_ff2   <= req_ff1;
        req_ff2_d <= req_ff2;
    end
    wire tx_start_pulse = req_ff2 ^ req_ff2_d;

    // Такой же toggle-синхронизатор для ARP-события из домена eth_rx_clk.
    reg arp_ff1 = 1'b0, arp_ff2 = 1'b0, arp_ff2_d = 1'b0;
    always @(posedge eth_tx_clk) begin
        arp_ff1   <= arp_req_toggle;
        arp_ff2   <= arp_ff1;
        arp_ff2_d <= arp_ff2;
    end
    wire arp_start_pulse = arp_ff2 ^ arp_ff2_d;

    // И для программного запроса передачи из домена sys_clk.
    reg sw_ff1 = 1'b0, sw_ff2 = 1'b0, sw_ff2_d = 1'b0;
    always @(posedge eth_tx_clk) begin
        sw_ff1   <= sw_tx_req_toggle;
        sw_ff2   <= sw_ff1;
        sw_ff2_d <= sw_ff2;
    end
    wire sw_start_pulse = sw_ff2 ^ sw_ff2_d;

    // ---------------------------------------------------------------
    // Содержимое кадров (без preamble/SFD/FCS)
    // ---------------------------------------------------------------
    localparam integer IFG_CYCLES = 24;  // 12 байт-тактов межкадрового интервала

    localparam FRAME_HEARTBEAT = 2'd0;
    localparam FRAME_ARP_REPLY = 2'd1;
    localparam FRAME_SW_TX     = 2'd2;

    reg [1:0]  frame_sel   = FRAME_HEARTBEAT;
    reg [47:0] latched_sha = 48'h0; // латчится в момент старта ARP-ответа
    reg [31:0] latched_spa = 32'h0;
    reg [7:0]  latched_sw_len = 8'h0;

    // frame_sel=0: heartbeat (62 байта). frame_sel=1: ARP-ответ (42 байта
    // содержимого + паддинг нулями до 60 — минимальный размер кадра Ethernet).
    function [7:0] frame_byte;
        input        sel;
        input [5:0]  idx;
        begin
            if (sel) begin
                case (idx)
                    // Dst MAC = кому отвечаем (SHA из запроса)
                    6'd0: frame_byte = latched_sha[47:40]; 6'd1: frame_byte = latched_sha[39:32];
                    6'd2: frame_byte = latched_sha[31:24]; 6'd3: frame_byte = latched_sha[23:16];
                    6'd4: frame_byte = latched_sha[15:8];  6'd5: frame_byte = latched_sha[7:0];
                    // Src MAC = наш
                    6'd6: frame_byte = 8'h02; 6'd7: frame_byte = 8'h00; 6'd8: frame_byte = 8'h00;
                    6'd9: frame_byte = 8'h00; 6'd10: frame_byte = 8'h00; 6'd11: frame_byte = 8'h01;
                    // EtherType = ARP
                    6'd12: frame_byte = 8'h08; 6'd13: frame_byte = 8'h06;
                    // ARP: HTYPE=1, PTYPE=0x0800, HLEN=6, PLEN=4, OPER=2 (reply)
                    6'd14: frame_byte = 8'h00; 6'd15: frame_byte = 8'h01;
                    6'd16: frame_byte = 8'h08; 6'd17: frame_byte = 8'h00;
                    6'd18: frame_byte = 8'h06;
                    6'd19: frame_byte = 8'h04;
                    6'd20: frame_byte = 8'h00; 6'd21: frame_byte = 8'h02;
                    // SHA = наш MAC
                    6'd22: frame_byte = 8'h02; 6'd23: frame_byte = 8'h00; 6'd24: frame_byte = 8'h00;
                    6'd25: frame_byte = 8'h00; 6'd26: frame_byte = 8'h00; 6'd27: frame_byte = 8'h01;
                    // SPA = наш IP 192.168.1.10
                    6'd28: frame_byte = 8'hC0; 6'd29: frame_byte = 8'hA8; 6'd30: frame_byte = 8'h01; 6'd31: frame_byte = 8'h0A;
                    // THA = кому отвечаем (SHA из запроса)
                    6'd32: frame_byte = latched_sha[47:40]; 6'd33: frame_byte = latched_sha[39:32];
                    6'd34: frame_byte = latched_sha[31:24]; 6'd35: frame_byte = latched_sha[23:16];
                    6'd36: frame_byte = latched_sha[15:8];  6'd37: frame_byte = latched_sha[7:0];
                    // TPA = IP того, кто спрашивал (SPA из запроса)
                    6'd38: frame_byte = latched_spa[31:24]; 6'd39: frame_byte = latched_spa[23:16];
                    6'd40: frame_byte = latched_spa[15:8];  6'd41: frame_byte = latched_spa[7:0];
                    default: frame_byte = 8'h00;  // паддинг до минимума кадра 60 байт
                endcase
            end else begin
                case (idx)
                    // Dst MAC: FF:FF:FF:FF:FF:FF (broadcast)
                    6'd0: frame_byte = 8'hFF; 6'd1: frame_byte = 8'hFF; 6'd2: frame_byte = 8'hFF;
                    6'd3: frame_byte = 8'hFF; 6'd4: frame_byte = 8'hFF; 6'd5: frame_byte = 8'hFF;
                    // Src MAC: 02:00:00:00:00:01 (локально администрируемый)
                    6'd6: frame_byte = 8'h02; 6'd7: frame_byte = 8'h00; 6'd8: frame_byte = 8'h00;
                    6'd9: frame_byte = 8'h00; 6'd10: frame_byte = 8'h00; 6'd11: frame_byte = 8'h01;
                    // EtherType = IPv4
                    6'd12: frame_byte = 8'h08; 6'd13: frame_byte = 8'h00;
                    // IPv4-заголовок (20 байт)
                    6'd14: frame_byte = 8'h45; // Version=4, IHL=5
                    6'd15: frame_byte = 8'h00; // DSCP/ECN
                    6'd16: frame_byte = 8'h00; 6'd17: frame_byte = 8'h30; // Total Length = 48
                    6'd18: frame_byte = 8'h00; 6'd19: frame_byte = 8'h00; // Identification
                    6'd20: frame_byte = 8'h40; 6'd21: frame_byte = 8'h00; // Flags=DF, Frag Offset=0
                    6'd22: frame_byte = 8'h40; // TTL = 64
                    6'd23: frame_byte = 8'h11; // Protocol = UDP (17)
                    6'd24: frame_byte = 8'h79; 6'd25: frame_byte = 8'h0B; // Header checksum (const.)
                    6'd26: frame_byte = 8'hC0; 6'd27: frame_byte = 8'hA8; 6'd28: frame_byte = 8'h01; 6'd29: frame_byte = 8'h0A; // Src IP 192.168.1.10
                    6'd30: frame_byte = 8'hFF; 6'd31: frame_byte = 8'hFF; 6'd32: frame_byte = 8'hFF; 6'd33: frame_byte = 8'hFF; // Dst IP 255.255.255.255
                    // UDP-заголовок (8 байт)
                    6'd34: frame_byte = 8'hC3; 6'd35: frame_byte = 8'h50; // Src port 50000
                    6'd36: frame_byte = 8'hC3; 6'd37: frame_byte = 8'h50; // Dst port 50000
                    6'd38: frame_byte = 8'h00; 6'd39: frame_byte = 8'h1C; // UDP length = 28
                    6'd40: frame_byte = 8'h00; 6'd41: frame_byte = 8'h00; // UDP checksum = 0 (необязателен для IPv4)
                    // Payload: "Hello, Linux! seq=" + 2-байтный счётчик (idx 60,61 — см. cur_byte)
                    6'd42: frame_byte = "H"; 6'd43: frame_byte = "e"; 6'd44: frame_byte = "l"; 6'd45: frame_byte = "l";
                    6'd46: frame_byte = "o"; 6'd47: frame_byte = ","; 6'd48: frame_byte = " "; 6'd49: frame_byte = "L";
                    6'd50: frame_byte = "i"; 6'd51: frame_byte = "n"; 6'd52: frame_byte = "u"; 6'd53: frame_byte = "x";
                    6'd54: frame_byte = "!"; 6'd55: frame_byte = " "; 6'd56: frame_byte = "s"; 6'd57: frame_byte = "e";
                    6'd58: frame_byte = "q"; 6'd59: frame_byte = "=";
                    default: frame_byte = 8'h00;
                endcase
            end
        end
    endfunction

    // Nibble-параллельный CRC32 (Ethernet FCS): 4 бита за такт, LSB бита вперёд,
    // reflected-полином 0xEDB88320 (та же схема, что в zlib/PNG). init=all-ones,
    // финал = побитовая инверсия накопленного регистра.
    function [31:0] crc32_nibble;
        input [31:0] crc_in;
        input [3:0]  d;
        integer i;
        reg [31:0] c;
        reg        fb;
        begin
            c = crc_in;
            for (i = 0; i < 4; i = i + 1) begin
                fb = d[i] ^ c[0];
                c  = c >> 1;
                if (fb) c = c ^ 32'hEDB88320;
            end
            crc32_nibble = c;
        end
    endfunction

    // ---------------------------------------------------------------
    // FSM передачи (домен eth_tx_clk)
    // ---------------------------------------------------------------
    localparam S_IDLE     = 3'd0;
    localparam S_PREAMBLE = 3'd1;
    localparam S_SFD      = 3'd2;
    localparam S_DATA     = 3'd3;
    localparam S_FCS      = 3'd4;
    localparam S_IFG      = 3'd5;

    reg [2:0] state    = S_IDLE;
    reg [2:0] pre_idx  = 0;   // 0..6   — байт преамбулы
    reg [7:0] byte_idx = 0;   // 0..255 — байт данных (расширено под sw_tx буфер)
    reg [1:0] fcs_idx  = 0;   // 0..3   — байт FCS
    reg [4:0] ifg_cnt  = 0;   // 0..23  — такт межкадрового интервала
    reg       nib_sel  = 1'b0; // 0 = младший ниббл байта, 1 = старший

    reg [31:0] crc_reg = 32'hFFFFFFFF;
    reg [15:0] seq_cnt = 16'h0000;

    wire [8:0] nbytes_current = (frame_sel == FRAME_ARP_REPLY) ? 9'd60 :
                                 (frame_sel == FRAME_SW_TX)     ? {1'b0, latched_sw_len} :
                                                                   9'd62;

    assign tx_buf_raddr = byte_idx;

    wire [7:0] cur_byte  = (frame_sel == FRAME_SW_TX) ? tx_buf_rdata :
                            (frame_sel == FRAME_HEARTBEAT && byte_idx == 8'd60) ? seq_cnt[15:8] :
                            (frame_sel == FRAME_HEARTBEAT && byte_idx == 8'd61) ? seq_cnt[7:0]  :
                            frame_byte(frame_sel[0], byte_idx[5:0]);
    wire [3:0] cur_nibble = nib_sel ? cur_byte[7:4] : cur_byte[3:0];

    wire [31:0] fcs_final = ~crc_reg;
    wire [7:0]  fcs_byte  = (fcs_idx == 2'd0) ? fcs_final[7:0]   :
                             (fcs_idx == 2'd1) ? fcs_final[15:8]  :
                             (fcs_idx == 2'd2) ? fcs_final[23:16] :
                                                  fcs_final[31:24];
    wire [3:0] fcs_nibble = nib_sel ? fcs_byte[7:4] : fcs_byte[3:0];

    // next-state / счётчики
    always @(posedge eth_tx_clk) begin
        case (state)
            S_IDLE: begin
                nib_sel    <= 1'b0;
                crc_reg    <= 32'hFFFFFFFF;
                sw_tx_busy <= 1'b0;
                if (arp_start_pulse) begin
                    frame_sel   <= FRAME_ARP_REPLY;
                    latched_sha <= arp_req_sha;
                    latched_spa <= arp_req_spa;
                    state       <= S_PREAMBLE;
                    pre_idx     <= 0;
                end else if (sw_start_pulse) begin
                    frame_sel      <= FRAME_SW_TX;
                    latched_sw_len <= sw_tx_len;
                    sw_tx_busy     <= 1'b1;
                    state          <= S_PREAMBLE;
                    pre_idx        <= 0;
                end else if (tx_start_pulse) begin
                    frame_sel <= FRAME_HEARTBEAT;
                    state     <= S_PREAMBLE;
                    pre_idx   <= 0;
                end
            end

            S_PREAMBLE: begin
                if (!nib_sel) begin
                    nib_sel <= 1'b1;
                end else begin
                    nib_sel <= 1'b0;
                    if (pre_idx == 3'd6) begin
                        state <= S_SFD;
                    end else begin
                        pre_idx <= pre_idx + 1'b1;
                    end
                end
            end

            S_SFD: begin
                if (!nib_sel) begin
                    nib_sel <= 1'b1;
                end else begin
                    nib_sel  <= 1'b0;
                    byte_idx <= 0;
                    state    <= S_DATA;
                end
            end

            S_DATA: begin
                crc_reg <= crc32_nibble(crc_reg, cur_nibble);
                if (!nib_sel) begin
                    nib_sel <= 1'b1;
                end else begin
                    nib_sel <= 1'b0;
                    if (byte_idx == nbytes_current[7:0] - 1'b1) begin
                        fcs_idx <= 0;
                        state   <= S_FCS;
                    end else begin
                        byte_idx <= byte_idx + 1'b1;
                    end
                end
            end

            S_FCS: begin
                if (!nib_sel) begin
                    nib_sel <= 1'b1;
                end else begin
                    nib_sel <= 1'b0;
                    if (fcs_idx == 2'd3) begin
                        state   <= S_IFG;
                        ifg_cnt <= 0;
                        if (frame_sel == FRAME_HEARTBEAT) seq_cnt <= seq_cnt + 1'b1;
                    end else begin
                        fcs_idx <= fcs_idx + 1'b1;
                    end
                end
            end

            S_IFG: begin
                if (ifg_cnt == IFG_CYCLES - 1) begin
                    state <= S_IDLE;
                end else begin
                    ifg_cnt <= ifg_cnt + 1'b1;
                end
            end

            default: state <= S_IDLE;
        endcase
    end

    // выходная логика (Moore: только функция state/счётчиков)
    always @* begin
        eth_tx_en = 1'b0;
        eth_txd   = 4'h0;
        case (state)
            S_PREAMBLE: begin
                eth_tx_en = 1'b1;
                eth_txd   = 4'h5;                    // 0x55, ниббл симметричен
            end
            S_SFD: begin
                eth_tx_en = 1'b1;
                eth_txd   = nib_sel ? 4'hD : 4'h5;    // 0xD5
            end
            S_DATA: begin
                eth_tx_en = 1'b1;
                eth_txd   = cur_nibble;
            end
            S_FCS: begin
                eth_tx_en = 1'b1;
                eth_txd   = fcs_nibble;
            end
            default: begin
                eth_tx_en = 1'b0;
                eth_txd   = 4'h0;
            end
        endcase
    end

endmodule
