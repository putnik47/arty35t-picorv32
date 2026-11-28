# Симуляция DDR3-тракта (арбитр + CPU-мост + DMA) с настоящим MIG и
# моделью DDR3 от Micron. Требует, чтобы MIG уже был сгенерирован
# (create_project.tcl), — берём его исходники из picorv32_project.gen.
# Запуск из корня arty35t-picorv32:  powershell -File sim\run_ddr3_sim.ps1
$ErrorActionPreference = "Stop"
$env:PATH = "C:\Xilinx\Vivado\2024.2\bin;$env:PATH"

$root = Split-Path -Parent $PSScriptRoot
$mig  = "$root\picorv32_project\picorv32_project.gen\sources_1\ip\mig_7series_0\mig_7series_0"
$rtl  = "$mig\user_design\rtl"
$work = "$root\sim\xsim_ddr3"
New-Item -ItemType Directory -Force $work | Out-Null
Push-Location $work
try {
    # MIG: всё из user_design/rtl, но вместо mig_7series_0_mig.v — его
    # симуляционный двойник (SIMULATION="TRUE", SIM_BYPASS_INIT_CAL="FAST")
    # (список — через .prj-файл: иначе упираемся в лимит длины командной строки Windows)
    $prj = Get-ChildItem -Recurse "$rtl" -Filter *.v |
        Where-Object { $_.Name -ne "mig_7series_0_mig.v" } |
        ForEach-Object { 'verilog work "' + ($_.FullName -replace '\\','/') + '"' }
    Set-Content -Path "$work\mig_files.prj" -Value $prj -Encoding ascii

    xvlog --nolog -prj "$work\mig_files.prj"
    if ($LASTEXITCODE -ne 0) { throw "xvlog MIG" }

    xvlog --nolog -sv -d x2Gb -d sg15E -d x16 `
        -i "$mig\example_design\sim" "$mig\example_design\sim\ddr3_model.sv"
    if ($LASTEXITCODE -ne 0) { throw "xvlog ddr3_model" }

    xvlog --nolog "$root\src\ddr3_arbiter.v" "$root\src\ddr3_adapter.v" `
        "$root\src\ddr3_dma.v" "$root\sim\tb_ddr3_arb.v" `
        "C:\Xilinx\Vivado\2024.2\data\verilog\src\glbl.v"
    if ($LASTEXITCODE -ne 0) { throw "xvlog DUT" }

    xelab --nolog -L unisims_ver -L secureip -timescale 1ps/1ps `
        work.tb_ddr3_arb work.glbl -s tb_ddr3_arb_sim
    if ($LASTEXITCODE -ne 0) { throw "xelab" }

    xsim --nolog tb_ddr3_arb_sim -R
}
finally { Pop-Location }
