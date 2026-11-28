`timescale 1ns / 1ps

// Этап 3: MII-приёмник. Сканирует преамбулу/SFD (устойчиво к тому, что PHY
// может отдать разное число байт 0x55), собирает кадр побайтно и разбирает
// EtherType / IPv4 Protocol / UDP Dst Port. Заголовок IPv4 считаем без
// опций (IHL=5, 20 байт) — для трафика этого проекта и обычного трафика ОС
// этого достаточно; поддержка опций добавится, если реально понадобится.
//
// Длина кадра заранее не известна (граница — падение rx_dv), поэтому CRC32
// кормится с задержкой в 4 байта: последние 4 принятых байта хранятся в
// сдвиговом регистре fcs_sr и НЕ подаются в crc_reg, пока не станет известно,
// что кадр закончился — тогда crc_reg (без учёта тех 4 байт) сравнивается с
// fcs_sr. rx_er (сигнал ошибки PHY) не проверяется — для контролируемого
// bring-up-стенда достаточно проверки FCS.
//
// Этап 4: дополнительно разбираем ARP-payload (OPER/SHA/SPA/TPA). Если это
// ARP-запрос (OPER=1) на наш IP (TPA=192.168.1.10) — переключаем
// arp_req_toggle и держим SHA/SPA в отдельных "hold"-регистрах, стабильных
// до следующего такого события: mii_tx синхронизирует toggle в свой домен
// eth_tx_clk и по нему собирает и шлёт ARP-ответ.
//
// Этап 5 (PicoRV32-периферия): параллельно с разбором полей пишем каждый
// байт кадра во внешний RX-буфер (LUTRAM, 256 байт), чтобы софт мог прочитать
// кадр целиком. Буферизация одинарная: если предыдущий кадр ещё не подтверждён
// (rx_ack), новый кадр просто не записывается (rx_valid не выставляется) —
// защита от того, что CPU читает буфер, а его в это время перезаписывают.
module mii_rx (
    input  wire eth_rx_clk,
    input  wire eth_rx_dv,
    input  wire [3:0] eth_rxd,

    output wire frame_led,  // стретч-импульс: принят любой кадр с валидным FCS
    output wire udp_led,    // стретч-импульс: валидный IPv4/UDP-кадр на порт 50000

    output reg          arp_req_toggle = 1'b0,  // домен eth_rx_clk; mii_tx сам синхронизирует
    output reg  [47:0]  arp_req_sha    = 48'h0,
    output reg  [31:0]  arp_req_spa    = 32'h0,

    // Буфер принятого кадра для CPU (домен eth_rx_clk на записи)
    output reg  [7:0]   rx_buf_waddr = 8'h0,
    output reg  [7:0]   rx_buf_wdata = 8'h0,
    output reg          rx_buf_we    = 1'b0,
    output reg          rx_valid     = 1'b0,   // домен eth_rx_clk; верхний уровень синхронизирует в sys_clk
    output reg  [7:0]   rx_len       = 8'h0,
    input  wire         rx_ack_toggle,          // из sys_clk — синхронизируем сами

    // Диагностика (временная): считает КАЖДОЕ обнаружение кадра с валидным
    // FCS, независимо от rx_valid/ACK — чтобы понять реальную частоту
    // срабатываний отдельно от software-подтверждения.
    output reg  [7:0]   cap_count    = 8'h0
);

    localparam [31:0] OUR_IP = 32'hC0A8010A;  // 192.168.1.10 — тот же адрес, что зашит в mii_tx

    // nibble-параллельный CRC32 (Ethernet FCS), как в mii_tx.v: poly 0xEDB88320,
    // LSB бита вперёд, init=all-ones.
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

    localparam S_IDLE = 2'd0;
    localparam S_PRE  = 2'd1;
    localparam S_DATA = 2'd2;

    reg [1:0]  state    = S_IDLE;
    reg        nib_sel  = 1'b0;   // 0 = ждём младший ниббл байта, 1 = ждём старший
    reg [3:0]  nib_lo    = 4'h0;
    reg [10:0] byte_idx  = 0;     // счётчик байт данных (после SFD)

    reg [31:0] crc_reg  = 32'hFFFFFFFF;
    reg [31:0] fcs_sr   = 32'h0;  // последние 4 принятых байта (сдвиг новыми в младшую часть)

    reg [15:0] ethertype = 16'h0;
    reg [7:0]  ip_proto  = 8'h0;
    reg [15:0] udp_dport = 16'h0;

    reg [15:0] arp_oper = 16'h0;
    reg [47:0] arp_sha  = 48'h0;
    reg [31:0] arp_spa  = 32'h0;
    reg [31:0] arp_tpa  = 32'h0;

    wire [7:0] rx_byte_now = {eth_rxd, nib_lo};

    // ожидаемый FCS в порядке передачи по проводу (байт0 = младший байт CRC)
    wire [31:0] expected_fcs      = ~crc_reg;
    wire [31:0] expected_fcs_wire = {expected_fcs[7:0], expected_fcs[15:8],
                                      expected_fcs[23:16], expected_fcs[31:24]};
    wire        fcs_ok            = (fcs_sr == expected_fcs_wire);

    reg frame_pulse = 1'b0;
    reg udp_pulse   = 1'b0;

    // Toggle-синхронизатор ACK из домена sys_clk (тот же паттерн, что и в mii_tx.v)
    reg ack_ff1 = 1'b0, ack_ff2 = 1'b0, ack_ff2_d = 1'b0;
    always @(posedge eth_rx_clk) begin
        ack_ff1   <= rx_ack_toggle;
        ack_ff2   <= ack_ff1;
        ack_ff2_d <= ack_ff2;
    end
    wire rx_ack_pulse = ack_ff2 ^ ack_ff2_d;

    always @(posedge eth_rx_clk) begin
        frame_pulse <= 1'b0;
        udp_pulse   <= 1'b0;
        rx_buf_we   <= 1'b0;

        if (rx_ack_pulse) rx_valid <= 1'b0;

        if (eth_rx_dv) begin
            case (state)
                S_IDLE: begin
                    // eth_rx_dv поднялся синхронно с первым ниббл ом преамбулы —
                    // его нужно сразу захватить, иначе вся дальнейшая разбивка
                    // на байты съедет на пол-байта и SFD никогда не найдётся.
                    state   <= S_PRE;
                    nib_lo  <= eth_rxd;
                    nib_sel <= 1'b1;
                end

                S_PRE, S_DATA: begin
                    if (!nib_sel) begin
                        nib_lo  <= eth_rxd;
                        nib_sel <= 1'b1;
                    end else begin
                        nib_sel <= 1'b0;
                        if (state == S_PRE) begin
                            if (rx_byte_now == 8'h55) begin
                                // байт преамбулы — остаёмся в S_PRE
                            end else if (rx_byte_now == 8'hD5) begin
                                state    <= S_DATA;
                                byte_idx <= 0;
                                fcs_sr   <= 32'h0;
                                crc_reg  <= 32'hFFFFFFFF;
                            end else begin
                                state <= S_IDLE;  // не преамбула и не SFD — кадр не распознан
                            end
                        end else begin // S_DATA
                            if (byte_idx == 11'd12) ethertype[15:8] <= rx_byte_now;
                            if (byte_idx == 11'd13) ethertype[7:0]  <= rx_byte_now;
                            if (byte_idx == 11'd23) ip_proto        <= rx_byte_now;
                            if (byte_idx == 11'd36) udp_dport[15:8] <= rx_byte_now;
                            if (byte_idx == 11'd37) udp_dport[7:0]  <= rx_byte_now;

                            // ARP payload (валиден только если ethertype окажется 0x0806,
                            // но байты можно копить безусловно — для IPv4-кадров это
                            // просто хвост IP/UDP-заголовка, никем не используется)
                            if (byte_idx == 11'd20) arp_oper[15:8] <= rx_byte_now;
                            if (byte_idx == 11'd21) arp_oper[7:0]  <= rx_byte_now;
                            if (byte_idx == 11'd22) arp_sha[47:40] <= rx_byte_now;
                            if (byte_idx == 11'd23) arp_sha[39:32] <= rx_byte_now;
                            if (byte_idx == 11'd24) arp_sha[31:24] <= rx_byte_now;
                            if (byte_idx == 11'd25) arp_sha[23:16] <= rx_byte_now;
                            if (byte_idx == 11'd26) arp_sha[15:8]  <= rx_byte_now;
                            if (byte_idx == 11'd27) arp_sha[7:0]   <= rx_byte_now;
                            if (byte_idx == 11'd28) arp_spa[31:24] <= rx_byte_now;
                            if (byte_idx == 11'd29) arp_spa[23:16] <= rx_byte_now;
                            if (byte_idx == 11'd30) arp_spa[15:8]  <= rx_byte_now;
                            if (byte_idx == 11'd31) arp_spa[7:0]   <= rx_byte_now;
                            if (byte_idx == 11'd38) arp_tpa[31:24] <= rx_byte_now;
                            if (byte_idx == 11'd39) arp_tpa[23:16] <= rx_byte_now;
                            if (byte_idx == 11'd40) arp_tpa[15:8]  <= rx_byte_now;
                            if (byte_idx == 11'd41) arp_tpa[7:0]   <= rx_byte_now;

                            if (byte_idx >= 11'd4) begin
                                crc_reg <= crc32_nibble(crc32_nibble(crc_reg, fcs_sr[27:24]), fcs_sr[31:28]);
                            end
                            fcs_sr   <= {fcs_sr[23:0], rx_byte_now};

                            // пишем в буфер, только если предыдущий кадр уже подтверждён
                            // и ещё есть место (лишние байты сверх 256 просто отбрасываются)
                            if (!rx_valid && byte_idx < 11'd256) begin
                                rx_buf_waddr <= byte_idx[7:0];
                                rx_buf_wdata <= rx_byte_now;
                                rx_buf_we    <= 1'b1;
                            end

                            byte_idx <= byte_idx + 1'b1;
                        end
                    end
                end

                default: state <= S_IDLE;
            endcase
        end else begin
            // rx_dv упал — конец кадра (если он был)
            if (state == S_DATA && byte_idx >= 11'd4 && fcs_ok) begin
                frame_pulse <= 1'b1;
                cap_count   <= cap_count + 1'b1;
                if (ethertype == 16'h0800 && ip_proto == 8'h11 && udp_dport == 16'd50000)
                    udp_pulse <= 1'b1;
                if (ethertype == 16'h0806 && arp_oper == 16'h0001 && arp_tpa == OUR_IP) begin
                    arp_req_toggle <= ~arp_req_toggle;
                    arp_req_sha    <= arp_sha;
                    arp_req_spa    <= arp_spa;
                end
                if (!rx_valid) begin
                    rx_valid <= 1'b1;
                    // byte_idx считает ВСЕ принятые байты, включая 4 байта FCS
                    // в хвосте (мы не знаем заранее, где кончится кадр, поэтому
                    // FCS тоже проходит через обычный путь приёма) — вычитаем их,
                    // чтобы CPU видел длину именно полезных данных кадра
                    rx_len <= ((byte_idx - 11'd4) > 11'd255) ? 8'd255 : (byte_idx - 11'd4);
                end
            end
            state   <= S_IDLE;
            nib_sel <= 1'b0;
        end
    end

    // ---------------------------------------------------------------
    // LED: растягиваем однотактовый импульс до ~150 мс, чтобы был виден глазом
    // ---------------------------------------------------------------
    localparam integer STRETCH_CYCLES = 3_750_000;  // ~150 мс при 25 МГц

    reg [21:0] frame_led_cnt = 0;
    reg [21:0] udp_led_cnt   = 0;

    always @(posedge eth_rx_clk) begin
        frame_led_cnt <= frame_pulse ? STRETCH_CYCLES[21:0] :
                          (frame_led_cnt != 0 ? frame_led_cnt - 1'b1 : frame_led_cnt);
        udp_led_cnt   <= udp_pulse   ? STRETCH_CYCLES[21:0] :
                          (udp_led_cnt   != 0 ? udp_led_cnt   - 1'b1 : udp_led_cnt);
    end

    assign frame_led = (frame_led_cnt != 0);
    assign udp_led   = (udp_led_cnt   != 0);

endmodule
