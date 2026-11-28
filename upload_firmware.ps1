# Заливает firmware_c/app.bin на плату через UART-загрузчик (boot.c):
# отправляет 2 байта длины (little-endian) и сами байты прошивки.
# Загрузчик, получив их, кладёт байты по адресу 0x100 и прыгает туда.
#
# ВАЖНО: плата должна быть только что сброшена (питание/кнопка RESET/
# репрограммирование) — загрузчик ждёт данные только один раз после сброса,
# затем управление уходит в пользовательскую прошивку насовсем.
param(
    [string]$Port = "COM4",
    [string]$BinPath = "firmware_c/app.bin",
    [switch]$AssumeReady  # плата уже показала "BOOT" в другом терминале (например PuTTY)
                          # и просто ждёт байты дальше — новой строки "BOOT" уже не будет,
                          # т.к. загрузчик печатает её один раз. Использовать только если
                          # точно известно, что плата не переходила reset с тех пор.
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
    # Нельзя слать данные сразу после открытия порта: пока загрузчик
    # печатает "BOOT\r\n", он ещё не читает UART_DAT, а приёмный регистр
    # simpleuart однобайтовый БЕЗ защиты от перезаписи — байты длины могут
    # затереть друг друга, если прислать их слишком рано. Ждём саму строку
    # "BOOT" в потоке — надёжнее любой фиксированной паузы.
    if ($AssumeReady) {
        Write-Host "Пропускаю ожидание 'BOOT' (-AssumeReady) — предполагаю, что плата уже показала его раньше и ждёт байты."
    } else {
        Write-Host "Ожидание 'BOOT' от платы (нужен сброс/репрограммирование непосредственно перед этим)..."
        $seen = ""
        $deadline = (Get-Date).AddSeconds(10)
        while ($seen -notmatch "BOOT" -and (Get-Date) -lt $deadline) {
            try { $seen += $sp.ReadExisting() } catch [System.TimeoutException] { }
            Start-Sleep -Milliseconds 20
        }
        if ($seen -notmatch "BOOT") { throw "Не дождались 'BOOT' от платы за 10 секунд — сбрось/перепрограммируй плату и попробуй снова (или используй -AssumeReady, если 'BOOT' уже видел в другом терминале)" }
    }

    $sp.Write($header, 0, $header.Length)
    $sp.Write($bytes, 0, $bytes.Length)
    Write-Host "OK: отправлено $len байт в $Port"

    # Слушаем порт ещё немного, чтобы сразу увидеть "RUN" и баннер новой
    # прошивки здесь же, не открывая PuTTY заново (пока он не открыт, эти
    # строки больше никогда не появятся — печатаются один раз при старте).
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
