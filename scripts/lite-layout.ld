/* Read-only data used before the first input, next to the ELF headers. */
SECTIONS {
    .rodata.lite_start : { *(.rodata.lite_start) }
}
INSERT BEFORE .rodata;

SECTIONS {
    .text.lite_start : {
        *(.text._start .text._start_c)
        *(.text.__libc_start_main .text.libc_start_main_stage2 .text.libc_start_init)
        *(.text.__init_libc .text.__init_tls .text.static_init_tls .text.__copy_tls .text.__init_tp .text.__init_ssp)
        *(.text.dummy .text.dummy1 .text.__getauxval .text.getrlimit .text.sigaltstack .text.__set_thread_area .text.__syscall_ret)
        /* musl's assembly uses plain .text even with function sections. */
        *__set_thread_area.o(.text)
        *(.text.memcpy .text.memset .text.strnlen .text.strlen .text.memcmp .text.bcmp)
        *(.text..Lcompiler_rt.strlen .text..Lcompiler_rt.fastMemset .text..Lcompiler_rt.memcpy.memcpyFast)
        *(.text.main .text..Lcli.lite.writeAll .text..Lmem.eqlBytes)
    }
}
INSERT BEFORE .text;
