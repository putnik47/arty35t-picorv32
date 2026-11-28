OUTPUT_ARCH(riscv)
ENTRY(_start)

/* Загрузчик: живёт в самом начале RAM, зашивается в firmware.hex ОДИН РАЗ
   при синтезе. Дальше только он один запускается аппаратным сбросом;
   пользовательская прошивка грузится им по UART в область выше 0x100
   (см. link_app.ld) и туда же передаётся управление. */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 256
}

SECTIONS
{
    .text : {
        *(.text.start)
        *(.text*)
    } > RAM

    .rodata : { *(.rodata*) } > RAM
    .data   : { *(.data*) } > RAM

    .bss (NOLOAD) : {
        _bss_start = .;
        *(.bss*)
        *(COMMON)
        _bss_end = .;
    } > RAM

    _end = .;

    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
