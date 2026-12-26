#ifdef __APPLE__
.section __TEXT,__const
#define runtime_start _runtime_start
#define runtime_end _runtime_end
#elif defined(_WIN32)
.section .rdata,"dr"
#else
.section .rodata
#endif
#ifndef THORN_RUNTIME_TGZ
#define THORN_RUNTIME_TGZ ".cache/runtime.tgz"
#endif
.global runtime_start,runtime_end
runtime_start:
.incbin THORN_RUNTIME_TGZ
runtime_end:
#ifdef _WIN32
#ifndef THORN_SHIM_EXE
#define THORN_SHIM_EXE ".cache/shim.exe"
#endif
.global shim_start,shim_end
shim_start:
.incbin THORN_SHIM_EXE
shim_end:
#endif
#if !defined(__APPLE__) && !defined(_WIN32)
.section .note.GNU-stack,"",@progbits
#endif
