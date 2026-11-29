OUTPUT_ARCH(riscv)
ENTRY(_start)

/* Пользовательская прошивка: грузится загрузчиком по UART в память начиная
   с 0x100 (сразу после области загрузчика, см. link_boot.ld) и запускается
   прыжком, а не аппаратным сбросом. RAM 32 КБ; верхние 2 КБ (0x7800-0x7FFF)
   оставлены под стек, растущий вниз от 0x8000 (STACKADDR в soc_top.v). */
MEMORY
{
    RAM (rwx) : ORIGIN = 0x00000100, LENGTH = 0x7700
}

SECTIONS
{
    .text : {
        *(.text.start)
        *(.text*)
    } > RAM

    .rodata : { *(.rodata*) } > RAM
    .data   : { *(.data*) } > RAM

    .bss (NOLOAD) : ALIGN(4) {
        _bss_start = .;          /* выровнено: crt0 обнуляет словами (sw) */
        *(.bss*)
        *(COMMON)
        _bss_end = .;
    } > RAM

    _end = .;

    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.eh_frame*) }
}
