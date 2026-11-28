# Собирает firmware_c/boot.c (UART-загрузчик) и конвертирует в firmware.hex/
# firmware_sim.hex — единственная прошивка, которая когда-либо зашивается в
# BRAM при синтезе битстрима (см. link_boot.ld, soc_top.v). Запускать нужно
# только при изменении самого загрузчика — обычная пользовательская
# прошивка после этого грузится через build_firmware.ps1 + upload_firmware.ps1
# без пересборки битстрима.
$ErrorActionPreference = "Stop"
$toolchainDir = "C:\msys64-arm64\clangarm64\bin"
$env:PATH = "$toolchainDir;$env:PATH"

$targetFlags = @("--target=riscv32-unknown-elf", "-march=rv32i", "-mabi=ilp32")
$flags = $targetFlags + @("-nostdlib", "-ffreestanding", "-Os", "-Wall")

clang @targetFlags -nostdlib -c firmware_c/crt0.s -o crt0.o -integrated-as
if ($LASTEXITCODE -ne 0) { throw "Ассемблирование crt0.s не удалось" }

clang @flags -c firmware_c/boot.c -o boot.o
if ($LASTEXITCODE -ne 0) { throw "Компиляция boot.c не удалась" }

riscv32-unknown-elf-ld -T firmware_c/link_boot.ld -o firmware_c/boot.elf crt0.o boot.o
if ($LASTEXITCODE -ne 0) { throw "Линковка загрузчика не удалась" }
Remove-Item crt0.o, boot.o

riscv32-unknown-elf-objcopy -O binary firmware_c/boot.elf firmware_c/boot.bin

$MEM_WORDS = 8192  # должно совпадать с MEM_WORDS в soc_top.v

$bytes = [System.IO.File]::ReadAllBytes("firmware_c/boot.bin")
if ($bytes.Length -gt 256) { throw "Загрузчик не влезает в отведённые 256 байт: $($bytes.Length)" }

$lines = New-Object System.Collections.Generic.List[string]
$words = [Math]::Ceiling($bytes.Length / 4)
for ($i = 0; $i -lt $words; $i++) {
    $b0 = if ($i*4+0 -lt $bytes.Length) { [uint32]$bytes[$i*4+0] } else { 0 }
    $b1 = if ($i*4+1 -lt $bytes.Length) { [uint32]$bytes[$i*4+1] } else { 0 }
    $b2 = if ($i*4+2 -lt $bytes.Length) { [uint32]$bytes[$i*4+2] } else { 0 }
    $b3 = if ($i*4+3 -lt $bytes.Length) { [uint32]$bytes[$i*4+3] } else { 0 }
    $word = ($b3 -shl 24) -bor ($b2 -shl 16) -bor ($b1 -shl 8) -bor $b0
    $lines.Add("{0:x8}" -f $word)
}
for ($i = $words; $i -lt $MEM_WORDS; $i++) { $lines.Add("00000000") }

Set-Content -Path "firmware/firmware.hex"     -Value $lines -Encoding ascii
Set-Content -Path "firmware/firmware_sim.hex" -Value $lines -Encoding ascii

Write-Host "OK: загрузчик $($bytes.Length) байт (из 256 отведённых), memory image $MEM_WORDS слов"
