# Единая точка входа для "сменить прошивку без пересборки битстрима":
# 1) перепрограммирует FPGA (это единственный способ сбросить CPU на этой
#    плате — нет отдельной кнопки reset для user-логики, только полная
#    JTAG-перезагрузка, ~10 секунд, НЕ пересборка);
# 2) сразу заливает firmware_c/app.bin по UART.
#
# Делать эти два шага отдельно опасно: если просто вызвать upload_firmware.ps1
# без свежего сброса, байты уйдут не в загрузчик, а в УЖЕ РАБОТАЮЩЕЕ
# приложение — а у него есть цикл эха по UART, который отразит их обратно
# как "мусор" (на самом деле это будет содержимое самого app.bin).
param(
    [string]$Port = "COM4",
    [string]$BitFile = "picorv32_project\picorv32_project.runs\impl_1\soc_top.bit",
    [string]$BinPath = "firmware_c/app.bin"
)

$ErrorActionPreference = "Stop"
$vivado = "C:\Xilinx\Vivado\2024.2\bin\vivado.bat"

Write-Host "=== Перепрограммирование FPGA (сброс CPU) ==="
& $vivado -mode batch -source program_fpga.tcl -nolog -nojournal -tclargs $BitFile
if ($LASTEXITCODE -ne 0) { throw "program_fpga.tcl завершился с ошибкой" }

Write-Host "`n=== Заливка прошивки по UART ==="
& (Join-Path $PSScriptRoot "upload_firmware.ps1") -Port $Port -BinPath $BinPath -AssumeReady
