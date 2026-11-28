# Компилирует firmware_c/*.c через нативный ARM64 clang (MSYS2 clangarm64,
# см. reference-riscv-toolchain-arm64 в памяти) и линкует по адресу 0x100
# (link_app.ld) — это ПОЛЬЗОВАТЕЛЬСКАЯ прошивка, которая заливается на плату
# по UART загрузчиком (boot.c, см. build_boot.ps1), а не зашивается в
# битстрим. Результат — сырой firmware_c/app.bin для upload_firmware.ps1,
# плюс firmware_c/app_bytes.hex (один байт на строку) для симуляции.
param(
    [string]$Src = "firmware_c/main.c"
)

$ErrorActionPreference = "Stop"
$toolchainDir = "C:\msys64-arm64\clangarm64\bin"
$env:PATH = "$toolchainDir;$env:PATH"

$targetFlags = @("--target=riscv32-unknown-elf", "-march=rv32im", "-mabi=ilp32")
$flags = $targetFlags + @("-nostdlib", "-ffreestanding", "-Os", "-Wall")

clang @targetFlags -nostdlib -c firmware_c/crt0.s -o crt0.o -integrated-as
if ($LASTEXITCODE -ne 0) { throw "Ассемблирование crt0.s не удалось" }

clang @flags -c $Src -o main.o
if ($LASTEXITCODE -ne 0) { throw "Компиляция не удалась" }

riscv32-unknown-elf-ld -T firmware_c/link_app.ld -o firmware_c/app.elf crt0.o main.o
if ($LASTEXITCODE -ne 0) { throw "Линковка не удалась" }
Remove-Item crt0.o, main.o

riscv32-unknown-elf-objcopy -O binary firmware_c/app.elf firmware_c/app.bin

$bytes = [System.IO.File]::ReadAllBytes("firmware_c/app.bin")
$maxBytes = 0x7700  # link_app.ld: LENGTH = 0x7700 (0x100..0x7800, выше — стек)
if ($bytes.Length -gt $maxBytes) {
    throw "Прошивка не влезает в отведённые $maxBytes байт: $($bytes.Length)"
}

# Для симуляции: один байт на строку — сама тестовая последовательность
# байт, которую тестбенч "отправит по UART" загрузчику при симуляции.
$lines = foreach ($b in $bytes) { "{0:x2}" -f $b }
Set-Content -Path "firmware_c/app_bytes.hex" -Value $lines -Encoding ascii
Set-Content -Path "firmware_c/app_len.hex" -Value ("{0:x4}" -f $bytes.Length) -Encoding ascii

Write-Host "OK: app.bin = $($bytes.Length) байт (из $maxBytes доступных)"
