// Private ABI subset of llama.cpp tag b12589 `include/llama.h`
// (https://github.com/ggml-org/llama.cpp, MIT License, Copyright (c) 2023-2026
// The ggml authors; see THIRD_PARTY_NOTICES.md).
//
// Transcribed declaration-for-declaration from the upstream header whose
// SHA-256 is pinned as LLAMA_RUNTIME_HEADER_SHA256 in
// ThirdParty/llama-runtime.pin (and LlamaRuntimePin.headerSHA256). Only the
// types and the function signatures this bridge calls are reproduced; field
// order, types and enum values are unchanged so that by-value struct
// passing matches the pinned binary on arm64 (LP64, 4-byte C enums).
// Packaging refuses an embedded framework whose Headers/llama.h has any
// other hash. Opaque ggml types are reduced to pointers/ints of identical
// size and alignment. Do not edit without re-pinning both header and
// runtime and re-checking every layout assertion below.
//
// Never include the real llama.h alongside this file in the bridge. The
// packaging-time ABI check (scripts/llama-abi-check.c, run by
// scripts/embed-llama-runtime.sh) compiles a prefixed copy of this file next to
// the pinned framework's real llama.h and compares every transcribed struct
// (size, alignment, each field's offset, size and type) and enumerator value.
// Function signatures live in llama_b12589_abi_functions.h.

#ifndef AW_LLAMA_B12589_ABI_H
#define AW_LLAMA_B12589_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ---- ggml (reduced) ---------------------------------------------------------

enum ggml_log_level {
    GGML_LOG_LEVEL_NONE  = 0,
    GGML_LOG_LEVEL_DEBUG = 1,
    GGML_LOG_LEVEL_INFO  = 2,
    GGML_LOG_LEVEL_WARN  = 3,
    GGML_LOG_LEVEL_ERROR = 4,
    GGML_LOG_LEVEL_CONT  = 5,
};

// `enum ggml_type` is a plain C enum (int-sized); only its size matters here.
enum ggml_type { GGML_TYPE_F32 = 0, GGML_TYPE_F16 = 1 };

struct ggml_tensor;
typedef struct ggml_backend_device * ggml_backend_dev_t;
typedef struct ggml_backend_buffer_type * ggml_backend_buffer_type_t;
typedef bool (*ggml_abort_callback)(void * data);
typedef void (*ggml_log_callback)(enum ggml_log_level level, const char * text, void * user_data);
typedef bool (*ggml_backend_sched_eval_callback)(struct ggml_tensor * t, bool ask, void * user_data);

// ---- llama ------------------------------------------------------------------

struct llama_vocab;
struct llama_model;
struct llama_context;
struct llama_sampler;

typedef struct llama_memory_i * llama_memory_t;

typedef int32_t llama_pos;
typedef int32_t llama_token;
typedef int32_t llama_seq_id;

enum llama_rope_scaling_type {
    LLAMA_ROPE_SCALING_TYPE_UNSPECIFIED = -1,
    LLAMA_ROPE_SCALING_TYPE_NONE        = 0,
    LLAMA_ROPE_SCALING_TYPE_LINEAR      = 1,
    LLAMA_ROPE_SCALING_TYPE_YARN        = 2,
    LLAMA_ROPE_SCALING_TYPE_LONGROPE    = 3,
    LLAMA_ROPE_SCALING_TYPE_MAX_VALUE   = LLAMA_ROPE_SCALING_TYPE_LONGROPE,
};

enum llama_pooling_type {
    LLAMA_POOLING_TYPE_UNSPECIFIED = -1,
    LLAMA_POOLING_TYPE_NONE = 0,
    LLAMA_POOLING_TYPE_MEAN = 1,
    LLAMA_POOLING_TYPE_CLS  = 2,
    LLAMA_POOLING_TYPE_LAST = 3,
    LLAMA_POOLING_TYPE_RANK = 4,
};

enum llama_attention_type {
    LLAMA_ATTENTION_TYPE_UNSPECIFIED = -1,
    LLAMA_ATTENTION_TYPE_CAUSAL      = 0,
    LLAMA_ATTENTION_TYPE_NON_CAUSAL  = 1,
};

enum llama_flash_attn_type {
    LLAMA_FLASH_ATTN_TYPE_AUTO     = -1,
    LLAMA_FLASH_ATTN_TYPE_DISABLED = 0,
    LLAMA_FLASH_ATTN_TYPE_ENABLED  = 1,
};

enum llama_split_mode {
    LLAMA_SPLIT_MODE_NONE   = 0,
    LLAMA_SPLIT_MODE_LAYER  = 1,
    LLAMA_SPLIT_MODE_ROW    = 2,
    LLAMA_SPLIT_MODE_TENSOR = 3,
};

enum llama_load_mode {
    LLAMA_LOAD_MODE_AUTO       = -1,
    LLAMA_LOAD_MODE_NONE       =  0,
    LLAMA_LOAD_MODE_MMAP       =  1,
    LLAMA_LOAD_MODE_MLOCK      =  2,
    LLAMA_LOAD_MODE_MMAP_MLOCK =  3,
    LLAMA_LOAD_MODE_DIRECT_IO  =  4,
};

enum llama_lazy_mode {
    LLAMA_LAZY_MODE_OFF  = 0,
    LLAMA_LAZY_MODE_AUTO = 1,
    LLAMA_LAZY_MODE_ON   = 2,
};

enum llama_context_type {
    LLAMA_CONTEXT_TYPE_DEFAULT = 0,
    LLAMA_CONTEXT_TYPE_MTP     = 1,
};

typedef bool (*llama_progress_callback)(float progress, void * user_data);

typedef struct llama_batch {
    int32_t n_tokens;

    llama_token  *  token;
    float        *  embd;
    llama_pos    *  pos;
    int32_t      *  n_seq_id;
    llama_seq_id ** seq_id;
    int8_t       *  logits;
} llama_batch;

struct llama_model_kv_override;                 // only passed as a pointer (NULL)
struct llama_model_tensor_buft_override;        // only passed as a pointer (NULL)

struct llama_model_params {
    ggml_backend_dev_t * devices;
    const struct llama_model_tensor_buft_override * tensor_buft_overrides;

    int32_t n_gpu_layers;
    enum llama_split_mode split_mode;
    enum llama_load_mode  load_mode;

    enum llama_lazy_mode lazy_mode;

    int32_t main_gpu;

    const float * tensor_split;

    llama_progress_callback progress_callback;
    void * progress_callback_user_data;

    const struct llama_model_kv_override * kv_overrides;

    bool vocab_only;
    bool check_tensors;
    bool use_extra_bufts;
    bool no_host;
    bool no_alloc;
    bool load_mtp;
};

struct llama_sampler_seq_config {
    llama_seq_id           seq_id;
    struct llama_sampler * sampler;
};

struct llama_context_params {
    uint32_t n_ctx;
    uint32_t n_batch;
    uint32_t n_ubatch;
    uint32_t n_seq_max;
    uint32_t n_rs_seq;
    uint32_t n_outputs_max;
    uint32_t n_outputs_max_per_seq;
    int32_t  n_threads;
    int32_t  n_threads_batch;

    enum llama_context_type      ctx_type;
    enum llama_rope_scaling_type rope_scaling_type;
    enum llama_pooling_type      pooling_type;
    enum llama_attention_type    attention_type;
    enum llama_flash_attn_type   flash_attn_type;

    float    rope_freq_base;
    float    rope_freq_scale;
    float    yarn_ext_factor;
    float    yarn_attn_factor;
    float    yarn_beta_fast;
    float    yarn_beta_slow;
    uint32_t yarn_orig_ctx;

    ggml_backend_sched_eval_callback cb_eval;
    void * cb_eval_user_data;

    enum ggml_type type_k;
    enum ggml_type type_v;

    size_t moe_cache_size;
    float  moe_cache_cpu_share;

    ggml_abort_callback abort_callback;
    void *              abort_callback_data;

    bool embeddings;
    bool offload_kqv;
    bool no_perf;
    bool op_offload;
    bool swa_full;
    bool kv_unified;

    struct llama_sampler_seq_config * samplers;
    size_t                            n_samplers;

    struct llama_context * ctx_other;
};

typedef struct llama_sampler_chain_params {
    bool no_perf;
} llama_sampler_chain_params;

// ---- Layout self-checks (arm64 / LP64) ----------------------------------------
// These guard the transcription above against accidental edits only.
// Agreement with the real upstream declarations is proven at packaging time by
// scripts/llama-abi-check.c (compiled against the pinned framework's llama.h);
// the header hash pin ties that header to the embedded binary.

#if defined(__aarch64__) || defined(__arm64__)
_Static_assert(sizeof(enum llama_load_mode) == 4, "enum size");
_Static_assert(sizeof(enum ggml_type) == 4, "enum size");
_Static_assert(sizeof(struct llama_batch) == 56, "llama_batch layout");
_Static_assert(sizeof(struct llama_model_params) == 80, "llama_model_params layout");
_Static_assert(offsetof(struct llama_model_params, progress_callback) == 48, "llama_model_params layout");
_Static_assert(offsetof(struct llama_model_params, vocab_only) == 72, "llama_model_params layout");
_Static_assert(sizeof(struct llama_context_params) == 176, "llama_context_params layout");
_Static_assert(offsetof(struct llama_context_params, cb_eval) == 88, "llama_context_params layout");
_Static_assert(offsetof(struct llama_context_params, moe_cache_size) == 112, "llama_context_params layout");
_Static_assert(offsetof(struct llama_context_params, abort_callback) == 128, "llama_context_params layout");
_Static_assert(offsetof(struct llama_context_params, embeddings) == 144, "llama_context_params layout");
_Static_assert(offsetof(struct llama_context_params, samplers) == 152, "llama_context_params layout");
_Static_assert(sizeof(struct llama_sampler_chain_params) == 1, "llama_sampler_chain_params layout");
#endif

#endif // AW_LLAMA_B12589_ABI_H
