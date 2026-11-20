// Minimal C bridge to the optional, privately bundled llama.cpp runtime.
//
// The runtime is never linked: the app's launch minimum stays macOS 13.0 and
// a build without the framework runs unchanged. `aw_llama_runtime_open` loads
// exactly `<app>/Contents/Frameworks/llama.framework/Versions/A/llama`, derived
// from this process's own executable path (no search paths, no caller-supplied
// path, refused if any DYLD_* variable is set), resolves a fixed symbol list
// from that one image and verifies the symbols really come from it. Callers
// validate the file (layout, Mach-O, signature) before opening it.
//
// All model work is CPU-only (no GPU offload) so that cooperative
// cancellation via the abort callback (CPU backend) and the load progress
// callback actually stops native work. Sessions are not thread-safe: one
// caller thread at a time per session.

#ifndef AW_LLAMA_BRIDGE_H
#define AW_LLAMA_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum aw_llama_status {
    AW_LLAMA_OK = 0,
    AW_LLAMA_ERR_ARGUMENT = 1,
    AW_LLAMA_ERR_PATH = 2,
    AW_LLAMA_ERR_ENVIRONMENT = 3,
    AW_LLAMA_ERR_OPEN = 4,
    AW_LLAMA_ERR_IMAGE = 5,
    AW_LLAMA_ERR_SYMBOL = 6,
    AW_LLAMA_ERR_NOT_OPEN = 7,
    AW_LLAMA_ERR_LOAD = 8,
    AW_LLAMA_ERR_CANCELLED = 9,
    AW_LLAMA_ERR_CONTEXT = 10,
    AW_LLAMA_ERR_TOKENIZE = 11,
    AW_LLAMA_ERR_PROMPT_TOO_LONG = 12,
    AW_LLAMA_ERR_DECODE = 13,
    AW_LLAMA_ERR_OUTPUT_TOO_LONG = 14,
    AW_LLAMA_ERR_SAMPLER = 15,
    AW_LLAMA_ERR_MEMORY = 16,
} aw_llama_status;

typedef struct aw_llama_cancel aw_llama_cancel;
typedef struct aw_llama_session aw_llama_session;

/// Writes the exact runtime path for this process (NUL-terminated).
/// Returns AW_LLAMA_OK, or AW_LLAMA_ERR_PATH when the executable is not at
/// `<bundle>/Contents/MacOS/<name>` or the buffer is too small.
aw_llama_status aw_llama_runtime_path(char * buffer, size_t capacity);

/// Opens the runtime once per process (later calls return the first result;
/// the library is never unloaded). Installs a silent logger before any
/// other call so no prompt, output or model detail is logged.
aw_llama_status aw_llama_runtime_open(void);

/// Cooperative cancellation flag shared with native callbacks.
aw_llama_cancel * aw_llama_cancel_create(void);
void aw_llama_cancel_request(aw_llama_cancel * cancel);
bool aw_llama_cancel_is_requested(const aw_llama_cancel * cancel);
void aw_llama_cancel_free(aw_llama_cancel * cancel);

/// Loads a model (CPU only, memory-mapped, no repacked copies) and creates a
/// single-sequence context of `n_ctx` tokens. `cancel` aborts the load
/// through the progress callback.
aw_llama_status aw_llama_session_load(
    const char * model_path, int32_t n_threads, uint32_t n_ctx,
    aw_llama_cancel * cancel, aw_llama_session ** out_session);

/// Clears the context, tokenizes `prompt` (at most `max_prompt_tokens`), and
/// samples at most `max_new_tokens` tokens (top-k, temperature, seeded
/// distribution) until end-of-generation. Writes at most `output_capacity`
/// bytes of generated text (not NUL-terminated) and its length. `cancel`
/// aborts decoding (abort callback) and is checked between tokens.
aw_llama_status aw_llama_session_generate(
    aw_llama_session * session, const char * prompt, int32_t prompt_bytes,
    int32_t max_prompt_tokens, int32_t max_new_tokens,
    float temperature, int32_t top_k, uint32_t seed,
    aw_llama_cancel * cancel, char * output, int32_t output_capacity, int32_t * output_length);

void aw_llama_session_free(aw_llama_session * session);

#ifdef __cplusplus
}
#endif

#endif // AW_LLAMA_BRIDGE_H
