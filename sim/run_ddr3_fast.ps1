# Быстрая проверка логики DDR3-тракта (арбитр + CPU-мост + DMA) на
# поведенческой модели MIG (sim/mig_ui_model.v) — секунды, несколько
# случайных сидов backpressure/задержек. Настоящий MIG — run_ddr3_sim.ps1.
# Запуск из корня arty35t-picorv32:  powershell -File sim\run_ddr3_fast.ps1
param([int[]]$Seeds = @(1, 2, 3, 7, 42))
$ErrorActionPreference = "Stop"
$env:PATH = "C:\Xilinx\Vivado\2024.2\bin;$env:PATH"

$root = Split-Path -Parent $PSScriptRoot
$work = "$root\sim\xsim_ddr3_fast"
New-Item -ItemType Directory -Force $work | Out-Null
Push-Location $work
$failed = 0
try {
    foreach ($s in $Seeds) {
        # (сид — через файл: "-d X=1" ломается внутри xvlog.bat на знаке "=")
        Set-Content -Path "$work\tb_seed.vh" -Value "``define TB_SEED $s" -Encoding ascii
        xvlog --nolog -sv "$work\tb_seed.vh" "$root\src\ddr3_arbiter.v" "$root\src\ddr3_adapter.v" `
            "$root\src\ddr3_dma.v" "$root\sim\mig_ui_model.v" "$root\sim\tb_ddr3_arb.v" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "xvlog" }
        xelab --nolog -timescale 1ps/1ps work.tb_ddr3_arb -s fast_sim | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "xelab" }
        $out = xsim --nolog fast_sim -R
        Write-Output "===== seed $s ====="
        $out | Where-Object { $_ -match "---|FAIL|FATAL|ERROR|CHECK|FILL|err=|MIG:|TEST" }
        if (-not ($out -match "TEST PASSED")) { $failed++ }
    }
}
finally { Pop-Location }
if ($failed) { Write-Output "ИТОГ: $failed сид(ов) с ошибками"; exit 1 } else { Write-Output "ИТОГ: все сиды PASSED" }
