## Arty A7-35T — тактовый генератор 100 МГц
set_property -dict { PACKAGE_PIN E3    IOSTANDARD LVCMOS33 } [get_ports { CLK100MHZ }];
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports { CLK100MHZ }];

## Кнопка сброса платы — используется только для сброса MMCM тактирования DDR3
set_property -dict { PACKAGE_PIN C2    IOSTANDARD LVCMOS33 } [get_ports { ck_rst }];

## Светодиоды LD4-LD7
set_property -dict { PACKAGE_PIN H5    IOSTANDARD LVCMOS33 } [get_ports { led[0] }];
set_property -dict { PACKAGE_PIN J5    IOSTANDARD LVCMOS33 } [get_ports { led[1] }];
set_property -dict { PACKAGE_PIN T9    IOSTANDARD LVCMOS33 } [get_ports { led[2] }];
set_property -dict { PACKAGE_PIN T10   IOSTANDARD LVCMOS33 } [get_ports { led[3] }];

## USB-UART (тот же микро-USB, что и JTAG) — источник: Digilent Arty-A7-35-Master.xdc
set_property -dict { PACKAGE_PIN D10   IOSTANDARD LVCMOS33 } [get_ports { uart_rxd_out }];
set_property -dict { PACKAGE_PIN A9    IOSTANDARD LVCMOS33 } [get_ports { uart_txd_in }];

## Ethernet PHY (MII) — источник: Digilent Arty-A7-35-Master.xdc (см. arty35t-eth)
set_property -dict { PACKAGE_PIN G18   IOSTANDARD LVCMOS33 } [get_ports { eth_ref_clk }];
set_property -dict { PACKAGE_PIN C16   IOSTANDARD LVCMOS33 } [get_ports { eth_rstn }];
set_property -dict { PACKAGE_PIN F15   IOSTANDARD LVCMOS33 } [get_ports { eth_rx_clk }];
set_property -dict { PACKAGE_PIN H16   IOSTANDARD LVCMOS33 } [get_ports { eth_tx_clk }];
set_property -dict { PACKAGE_PIN G16   IOSTANDARD LVCMOS33 } [get_ports { eth_rx_dv }];
set_property -dict { PACKAGE_PIN D18   IOSTANDARD LVCMOS33 } [get_ports { eth_rxd[0] }];
set_property -dict { PACKAGE_PIN E17   IOSTANDARD LVCMOS33 } [get_ports { eth_rxd[1] }];
set_property -dict { PACKAGE_PIN E18   IOSTANDARD LVCMOS33 } [get_ports { eth_rxd[2] }];
set_property -dict { PACKAGE_PIN G17   IOSTANDARD LVCMOS33 } [get_ports { eth_rxd[3] }];
set_property -dict { PACKAGE_PIN H15   IOSTANDARD LVCMOS33 } [get_ports { eth_tx_en }];
set_property -dict { PACKAGE_PIN H14   IOSTANDARD LVCMOS33 } [get_ports { eth_txd[0] }];
set_property -dict { PACKAGE_PIN J14   IOSTANDARD LVCMOS33 } [get_ports { eth_txd[1] }];
set_property -dict { PACKAGE_PIN J13   IOSTANDARD LVCMOS33 } [get_ports { eth_txd[2] }];
set_property -dict { PACKAGE_PIN H17   IOSTANDARD LVCMOS33 } [get_ports { eth_txd[3] }];
set_property -dict { PACKAGE_PIN F16   IOSTANDARD LVCMOS33 } [get_ports { eth_mdc }];
set_property -dict { PACKAGE_PIN K13   IOSTANDARD LVCMOS33 } [get_ports { eth_mdio }];

## Такты MII от PHY — асинхронны системному домену
create_clock -add -name eth_rx_clk_pin -period 40.00 -waveform {0 20} [get_ports { eth_rx_clk }];
create_clock -add -name eth_tx_clk_pin -period 40.00 -waveform {0 20} [get_ports { eth_tx_clk }];

set_clock_groups -asynchronous \
    -group [get_clocks sys_clk_pin] \
    -group [get_clocks eth_rx_clk_pin] \
    -group [get_clocks eth_tx_clk_pin];

## Тактирование DDR3 (MIG): sys_clk_i/clk_ref_i — внутренние клоки от
## своего MMCM (u_ddr3_mmcm в soc_top.v), "System Clock: No Buffer" —
## MIG ждёт уже забуференный клок, не сырой вход с ножки.
create_generated_clock -name clk_ddr_fb  -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 1 -divide_by 1 [get_pins u_ddr3_bufg_fb/O]
create_generated_clock -name clk_ddr_sys -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 10 -divide_by 6 [get_pins u_ddr3_bufg_sys/O]
create_generated_clock -name clk_ddr_ref -source [get_pins u_ddr3_mmcm/CLKIN1] -multiply_by 10 -divide_by 5 [get_pins u_ddr3_bufg_ref/O]

## CDC: ddr3_adapter синхронизирует вручную (toggle, 2FF) между CLK100MHZ
## и ui_clk (тот, в свою очередь, порождён от sys_clk_i внутри самого MIG) —
## вся иерархия клоков от sys_clk_i асинхронна системному домену.
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks sys_clk_pin] \
    -group [get_clocks -include_generated_clocks clk_ddr_sys];
