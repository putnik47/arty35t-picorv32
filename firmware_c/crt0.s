.section .text.start
.global _start

_start:
    /* PicoRV32 сама кладёт STACKADDR в x2 при аппаратном сбросе, но этот
       crt0 используется и загрузчиком (запускается сбросом), и
       пользовательской прошивкой (запускается прыжком ИЗ загрузчика, без
       аппаратного сброса — sp там был бы неопределён без этой строки).
       0x8000 — вершина 32 КБ RAM (см. STACKADDR в soc_top.v). */
    li sp, 0x8000

    la t0, _bss_start
    la t1, _bss_end
1:
    bge t0, t1, 2f
    sw zero, 0(t0)
    addi t0, t0, 4
    j 1b
2:
    call main
3:
    j 3b
