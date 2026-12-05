#pragma once
typedef struct {
    int reserve, heap, virtual_alloc, x87, threads, monotonic;
    int passed;
} SkyrimRuntimeValidation;
SkyrimRuntimeValidation skyrim_runtime_validate(void);
