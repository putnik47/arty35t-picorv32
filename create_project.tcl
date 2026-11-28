# Запуск: vivado -mode batch -source create_project.tcl
set proj_name "picorv32_project"
set proj_dir  "./$proj_name"
set part      "xc7a35ticsg324-1L"

create_project $proj_name $proj_dir -part $part -force

# --- MIG 7-series IP (DDR3), сконфигурированный из эталонного mig.prj
# от Digilent для этой платы — см. arty35t-ddr3 (там же bring-up тест) ---
create_ip -name mig_7series -vendor xilinx.com -library ip -module_name mig_7series_0
set_property CONFIG.XML_INPUT_FILE [file normalize "./ip/mig.prj"] [get_ips mig_7series_0]
generate_target {instantiation_template} [get_ips mig_7series_0]
generate_target all [get_ips mig_7series_0]

set ip_root [file normalize "$proj_dir/$proj_name.gen/sources_1/ip/mig_7series_0/mig_7series_0"]

add_files -norecurse {
    ./src/picorv32.v
    ./src/picosoc_mem.v
    ./src/soc_ram.v
    ./src/simpleuart.v
    ./src/clk_25m_gen.v
    ./src/reset_gen.v
    ./src/mii_tx.v
    ./src/mii_rx.v
    ./src/mdio_ctrl.v
    ./src/eth_periph.v
    ./src/ddr3_arbiter.v
    ./src/ddr3_adapter.v
    ./src/ddr3_dma.v
    ./src/soc_top.v
}
set_property top soc_top [current_fileset]

# firmware.hex читается через $readmemh по относительному имени — Vivado
# должен видеть его в наборе источников, чтобы найти при элаборации.
add_files -norecurse ./firmware/firmware.hex
set_property file_type "Memory Initialization Files" [get_files firmware.hex]

add_files -fileset constrs_1 -norecurse ./constraints/arty_a7_35t_picorv32.xdc
add_files -fileset constrs_1 -norecurse "$ip_root/user_design/constraints/mig_7series_0.xdc"

update_compile_order -fileset sources_1

puts "CREATE_PROJECT_OK"
