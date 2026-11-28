# Обновление прошивки БЕЗ перепрограммирования FPGA через JTAG: посылает
# магический байт 0x01, который текущее приложение (main.c) распознаёт как
# команду "прыгни обратно в загрузчик" (адрес 0x0), затем как обычно ждёт
# "BOOT" и заливает firmware_c/app.bin.
#
# Работает только если на плате уже крутится прошивка С ЭТОЙ функцией
# (main.c из этого проекта, начиная с версии с REBOOT_TO_LOADER). Если на
# плате что-то другое (или она только что включена и ещё не прошита) —
# нужен reset_and_upload.ps1 (JTAG) хотя бы один раз.
param(
    [string]$Port = "COM4",
    [string]$BinPath = "firmware_c/app.bin"
)

$ErrorActionPreference = "Stop"

$bytes = [System.IO.File]::ReadAllBytes($BinPath)
if ($bytes.Length -gt 0x7700) { throw "Прошивка слишком большая: $($bytes.Length) байт" }

$len = $bytes.Length
$header = [byte[]]@(($len -band 0xFF), (($len -shr 8) -band 0xFF))

$sp = New-Object System.IO.Ports.SerialPort $Port, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$sp.ReadTimeout = 5000
$sp.Open()
try {
    Write-Host "Отправляю команду перезагрузки в загрузчик..."
    $sp.Write([byte[]]@(0x01), 0, 1)

    Write-Host "Ожидание 'BOOT' от платы..."
    $seen = ""
    $deadline = (Get-Date).AddSeconds(5)
    while ($seen -notmatch "BOOT" -and (Get-Date) -lt $deadline) {
        try { $seen += $sp.ReadExisting() } catch [System.TimeoutException] { }
        Start-Sleep -Milliseconds 20
    }
    if ($seen -notmatch "BOOT") { throw "Не дождались 'BOOT' — похоже, на плате сейчас не та прошивка (нужна поддержка REBOOT_TO_LOADER) или она не была ранее прошита через reset_and_upload.ps1" }

    $sp.Write($header, 0, $header.Length)
    $sp.Write($bytes, 0, $bytes.Length)
    Write-Host "OK: отправлено $len байт в $Port"

    Write-Host "--- вывод платы за следующие 6 секунд ---"
    $echoDeadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $echoDeadline) {
        try {
            $chunk = $sp.ReadExisting()
            if ($chunk) { Write-Host -NoNewline $chunk }
        } catch [System.TimeoutException] { }
        Start-Sleep -Milliseconds 20
    }
    Write-Host ""
    Write-Host "--- конец ---"
} finally {
    $sp.Close()
}
