# Проверка ядра PicoRV32 (FAST_MUL/DIV/BARREL_SHIFTER) и BRAM без такта
# ожидания: собирает firmware_c/core_test.c, кладёт в RAM с 0x100 (+ переход
# в слове 0) и гоняет sim/tb_core.v при ZERO_WAIT=0 и =1. Результаты
# (ошибки и контрольная сумма) должны совпасть, такты — уменьшиться.
# Запуск из корня arty35t-picorv32:  powershell -File sim\run_core_sim.ps1
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    powershell -NoProfile -File build_firmware.ps1 -Src firmware_c/core_test.c | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "build_firmware" }
} finally { Pop-Location }

$env:PATH = "C:\Xilinx\Vivado\2024.2\bin;$env:PATH"
$work = "$root\sim\xsim_core"
New-Item -ItemType Directory -Force $work | Out-Null

# образ RAM: слово 0 = jal x0, 0x100; с 0x100 — app.bin
$bytes = [System.IO.File]::ReadAllBytes("$root\firmware_c\app.bin")
$img = New-Object 'uint32[]' 8192
$img[0] = 0x1000006F
for ($i = 0; $i -lt $bytes.Length; $i++) {
    $w = 0x40 + [int][Math]::Floor($i / 4)
    $img[$w] = $img[$w] -bor ([uint32]$bytes[$i] -shl (8 * ($i % 4)))
}
Set-Content -Path "$work\core_test.hex" -Value ($img | ForEach-Object { "{0:x8}" -f $_ }) -Encoding ascii

Push-Location $work
try {
    foreach ($zw in 0, 1) {
        Set-Content -Path "$work\zw.vh" -Value "``define ZW $zw" -Encoding ascii
        xvlog --nolog "$work\zw.vh" "$root\src\picorv32.v" "$root\src\picosoc_mem.v" "$root\src\soc_ram.v" "$root\sim\tb_core.v" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "xvlog" }
        xelab --nolog work.tb_core -s core_sim | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "xelab" }
        xsim --nolog core_sim -R | Where-Object { $_ -match "ZERO_WAIT|CORE TEST|FATAL|ERROR" }
    }
} finally { Pop-Location }
