#ifndef JINGYU_LLAMA_H_
#define JINGYU_LLAMA_H_

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#define JY_API __declspec(dllexport)
#else
#define JY_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

JY_API void* jy_alloc(intptr_t size);
JY_API void jy_free(void* pointer);

JY_API int32_t jy_load(
    const uint8_t* path,
    intptr_t path_length,
    int32_t context_size,
    int32_t threads);

JY_API int32_t jy_generate(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens,
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written);

JY_API void jy_stop(void);
JY_API int32_t jy_unload(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // JINGYU_LLAMA_H_
