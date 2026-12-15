.section .rodata
.global runtime_start,runtime_end
runtime_start:
.incbin ".cache/runtime.tgz"
runtime_end:
.section .note.GNU-stack,"",@progbits
