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

/*
 * Status codes returned by every int32_t entry point:
 *   0  success
 *   1  generic native/allocation/decoding failure
 *   2  invalid argument, model not loaded, or no active pull-style stream
 *   3  cancelled by jy_stop() (or by jy_load()/jy_unload()/jy_generate_end()
 *      while another call was in flight)
 *   4  output buffer overflow (jy_generate only)
 *   5  busy: another operation owns the runtime
 *
 * One-shot generation (kept for compatibility):
 *   jy_generate() decodes the complete prompt, samples greedily up to
 *   max_tokens tokens and copies the complete raw UTF-8 output into the
 *   caller's buffer in one call. written stays 0 unless the call succeeds; a
 *   reply that does not fit output_capacity fails with 4.
 *
 * Pull-style streaming generation (v2 ABI):
 *   jy_generate_begin() validates the arguments and model state, tokenizes
 *   the prompt once, checks prompt tokens + max_tokens <= context size,
 *   creates a fresh llama_context and greedy sampler, decodes the prompt and
 *   keeps the generation state until jy_generate_end() (or until a terminal
 *   error/cancel reported by jy_generate_next()).
 *
 *   jy_generate_next() produces the next bounded chunk of raw UTF-8 bytes:
 *     - *written is 0..output_capacity and *done is 1 once all bytes have
 *       been delivered (EOG, token limit or a terminal error/cancel), else 0.
 *     - One call emits one token piece, or the next slice of a token piece
 *       that is larger than output_capacity. The remainder is retained
 *       internally and flushed by later calls; bytes are never split in a
 *       way that drops any, and no UTF-8 boundary is assumed (a multi-byte
 *       character may span several chunks).
 *     - Bytes are raw token bytes; there is no NUL terminator and the caller
 *       must use *written.
 *     - On a non-zero return (error, cancel, busy, or no active stream),
 *       *done is set to 1. Once a generation is terminal, every further
 *       call reports the same terminal code with *written = 0, *done = 1.
 *     - Invalid output pointers/capacity are rejected with 2 before the
 *       generation state is touched.
 *
 *   jy_generate_end() cancels/joins any in-flight begin/next call, releases
 *   the stream's context, sampler and pending bytes and clears cancellation,
 *   so the next jy_generate_begin() starts clean. It is safe and idempotent
 *   after completion, cancellation, an error, or no begin at all.
 *
 * Threading and lifecycle:
 *   - All entry points may be called from any thread, but the caller must
 *     serialize the runtime: at most one of jy_generate,
 *     jy_generate_begin/next/end, jy_load and jy_unload may be in progress
 *     at a time. jy_generate/jy_generate_begin/jy_generate_next never wait
 *     for the runtime: a concurrent attempt fails with 5 and does not disturb
 *     the running call. begin/next/end need not run on the same thread, but
 *     must not run concurrently with each other; call them in sequence
 *     (begin, then next in a loop until *done == 1, then end).
 *   - jy_stop() is lock-free and may be called from any thread at any time,
 *     including concurrently with jy_generate_begin, jy_generate_next,
 *     jy_generate or jy_load. It only arms cancellation; the running decode
 *     observes it through llama.cpp's abort callback and returns 3, and
 *     jy_generate_next() reports 3 with *done = 1. A stop armed while no
 *     generation is active is consumed by the next jy_generate_begin(),
 *     which returns 3 and clears it, so an idle stop cannot cancel a later
 *     generation. jy_generate_end() also clears it.
 *   - jy_generate_end() waits for an in-flight call to leave before releasing
 *     the stream. jy_load() and jy_unload() arm stop, wait for any in-flight
 *     call to leave, release the active stream's state and only then free
 *     the model; they never free the model while begin/next is executing.
 *     After such a preemption a later jy_generate_next() reports 2 (no active
 *     stream); the caller still owns calling jy_generate_end() to clean up.
 *   - A second jy_generate_begin() while a stream is active returns 5 and
 *     leaves the active stream untouched. jy_generate() while a stream is
 *     active returns 5. jy_load()/jy_unload() while a stream is active
 *     preempt it as described above.
 *   - Strings are passed as explicit byte pointer + length, never as
 *     NUL-terminated C strings. Prompts, paths and token text are never
 *     logged by this library.
 */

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

/* Pull-style streaming generation, ABI version 2. See the block comment. */
JY_API int32_t jy_generate_begin(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens);

JY_API int32_t jy_generate_next(
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written,
    int32_t* done);

JY_API int32_t jy_generate_end(void);

JY_API void jy_stop(void);
JY_API int32_t jy_unload(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // JINGYU_LLAMA_H_
