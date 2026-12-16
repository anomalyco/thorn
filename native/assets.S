#ifdef __APPLE__
.section __TEXT,__const
#define runtime_start _runtime_start
#define runtime_end _runtime_end
#else
.section .rodata
#endif
.global runtime_start,runtime_end
runtime_start:
.incbin ".cache/runtime.tgz"
runtime_end:
#ifndef __APPLE__
.section .note.GNU-stack,"",@progbits
#endif
