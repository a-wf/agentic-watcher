// Packaging-time ABI check for the llama.cpp bridge (compile-only; never linked
// or executed). scripts/embed-llama-runtime.sh compiles this file with
// `clang -fsyntax-only` for arm64 against:
//   - the pinned framework's real Headers/llama.h (and the ggml headers next to it),
//   - Sources/CLlamaBridge/llama_b12589_abi_functions.h (the bridge's function
//     signatures, here expanded over the REAL upstream types), and
//   - awsub_llama_b12589_abi.h: a copy of the bridge's hand-transcribed
//     Sources/CLlamaBridge/llama_b12589_abi.h with every llama_/LLAMA_/ggml_/GGML_
//     identifier prefixed `awsub_`, so both declarations coexist in one unit.
// Every _Static_assert below must hold, or the runtime is not embedded and
// packaging fails:
//   1. each transcribed struct: same size and alignment, and for EVERY
//      transcribed field the same offset, size, alignment and type (scalar
//      types compared directly; types naming llama/ggml declarations checked
//      against the exact real type on one side and its prefixed counterpart on
//      the other);
//   2. each transcribed enum: same size/signedness and every enumerator value;
//   3. each transcribed typedef (scalars, callbacks, handles);
//   4. each function the bridge resolves: the bridge's function-pointer type is
//      compatible with the type of the real upstream declaration.
// Keep the lists complete: adding a field, enumerator or function to the bridge
// headers requires adding it here.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "llama.h"
#include "llama_b12589_abi_functions.h"
#include "awsub_llama_b12589_abi.h"

#if !(defined(__aarch64__) || defined(__arm64__))
#error "The ABI check must be compiled for arm64 (the only embedded slice)."
#endif

#define AW_SAME(a, b) __builtin_types_compatible_p(a, b)
#define AW_REAL_FIELD(T, f) (((struct T *)0)->f)
#define AW_SUB_FIELD(T, f) (((struct awsub_##T *)0)->f)

#define AW_STRUCT(T)                                                                          \
    _Static_assert(sizeof(struct T) == sizeof(struct awsub_##T), #T ": size");                \
    _Static_assert(_Alignof(struct T) == _Alignof(struct awsub_##T), #T ": alignment")

#define AW_FIELD_LAYOUT(T, f)                                                                 \
    _Static_assert(offsetof(struct T, f) == offsetof(struct awsub_##T, f), #T "." #f ": offset"); \
    _Static_assert(sizeof(AW_REAL_FIELD(T, f)) == sizeof(AW_SUB_FIELD(T, f)), #T "." #f ": size"); \
    _Static_assert(_Alignof(__typeof__(AW_REAL_FIELD(T, f))) == _Alignof(__typeof__(AW_SUB_FIELD(T, f))), \
                   #T "." #f ": alignment")

// Field whose type names no llama/ggml declaration: identical type.
#define AW_FIELD(T, f)                                                                        \
    AW_FIELD_LAYOUT(T, f);                                                                    \
    _Static_assert(AW_SAME(__typeof__(AW_REAL_FIELD(T, f)), __typeof__(AW_SUB_FIELD(T, f))), #T "." #f ": type")

// Field whose type names a llama/ggml declaration: exact real type upstream and
// the prefixed counterpart of that same type in the transcription.
#define AW_FIELD_AS(T, f, real_type, sub_type)                                                \
    AW_FIELD_LAYOUT(T, f);                                                                    \
    _Static_assert(AW_SAME(__typeof__(AW_REAL_FIELD(T, f)), real_type), #T "." #f ": upstream type"); \
    _Static_assert(AW_SAME(__typeof__(AW_SUB_FIELD(T, f)), sub_type), #T "." #f ": transcribed type")

#define AW_ENUM(E)                                                                            \
    _Static_assert(sizeof(enum E) == sizeof(enum awsub_##E), #E ": size");                    \
    _Static_assert(((enum E)-1 < 0) == ((enum awsub_##E)-1 < 0), #E ": signedness")

#define AW_VALUE(V) _Static_assert((long long)(V) == (long long)(awsub_##V), #V ": value")

#define AW_FUNCTION(name) _Static_assert(AW_SAME(aw_fn_##name, __typeof__(&name)), #name ": signature")

// ---- 3. typedefs ---------------------------------------------------------------

_Static_assert(AW_SAME(llama_pos, awsub_llama_pos) && AW_SAME(llama_pos, int32_t), "llama_pos");
_Static_assert(AW_SAME(llama_token, awsub_llama_token) && AW_SAME(llama_token, int32_t), "llama_token");
_Static_assert(AW_SAME(llama_seq_id, awsub_llama_seq_id) && AW_SAME(llama_seq_id, int32_t), "llama_seq_id");
_Static_assert(AW_SAME(llama_memory_t, struct llama_memory_i *) &&
               AW_SAME(awsub_llama_memory_t, struct awsub_llama_memory_i *), "llama_memory_t");
_Static_assert(AW_SAME(ggml_backend_dev_t, struct ggml_backend_device *) &&
               AW_SAME(awsub_ggml_backend_dev_t, struct awsub_ggml_backend_device *), "ggml_backend_dev_t");
_Static_assert(AW_SAME(ggml_backend_buffer_type_t, struct ggml_backend_buffer_type *) &&
               AW_SAME(awsub_ggml_backend_buffer_type_t, struct awsub_ggml_backend_buffer_type *),
               "ggml_backend_buffer_type_t");
_Static_assert(AW_SAME(ggml_abort_callback, awsub_ggml_abort_callback) &&
               AW_SAME(ggml_abort_callback, bool (*)(void *)), "ggml_abort_callback");
_Static_assert(AW_SAME(llama_progress_callback, awsub_llama_progress_callback) &&
               AW_SAME(llama_progress_callback, bool (*)(float, void *)), "llama_progress_callback");
_Static_assert(AW_SAME(ggml_log_callback, void (*)(enum ggml_log_level, const char *, void *)) &&
               AW_SAME(awsub_ggml_log_callback, void (*)(enum awsub_ggml_log_level, const char *, void *)),
               "ggml_log_callback");
_Static_assert(AW_SAME(ggml_backend_sched_eval_callback, bool (*)(struct ggml_tensor *, bool, void *)) &&
               AW_SAME(awsub_ggml_backend_sched_eval_callback, bool (*)(struct awsub_ggml_tensor *, bool, void *)),
               "ggml_backend_sched_eval_callback");

// ---- 2. enums --------------------------------------------------------------------

AW_ENUM(ggml_log_level);
AW_VALUE(GGML_LOG_LEVEL_NONE);
AW_VALUE(GGML_LOG_LEVEL_DEBUG);
AW_VALUE(GGML_LOG_LEVEL_INFO);
AW_VALUE(GGML_LOG_LEVEL_WARN);
AW_VALUE(GGML_LOG_LEVEL_ERROR);
AW_VALUE(GGML_LOG_LEVEL_CONT);

AW_ENUM(ggml_type);
AW_VALUE(GGML_TYPE_F32);
AW_VALUE(GGML_TYPE_F16);

AW_ENUM(llama_rope_scaling_type);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_UNSPECIFIED);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_NONE);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_LINEAR);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_YARN);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_LONGROPE);
AW_VALUE(LLAMA_ROPE_SCALING_TYPE_MAX_VALUE);

AW_ENUM(llama_pooling_type);
AW_VALUE(LLAMA_POOLING_TYPE_UNSPECIFIED);
AW_VALUE(LLAMA_POOLING_TYPE_NONE);
AW_VALUE(LLAMA_POOLING_TYPE_MEAN);
AW_VALUE(LLAMA_POOLING_TYPE_CLS);
AW_VALUE(LLAMA_POOLING_TYPE_LAST);
AW_VALUE(LLAMA_POOLING_TYPE_RANK);

AW_ENUM(llama_attention_type);
AW_VALUE(LLAMA_ATTENTION_TYPE_UNSPECIFIED);
AW_VALUE(LLAMA_ATTENTION_TYPE_CAUSAL);
AW_VALUE(LLAMA_ATTENTION_TYPE_NON_CAUSAL);

AW_ENUM(llama_flash_attn_type);
AW_VALUE(LLAMA_FLASH_ATTN_TYPE_AUTO);
AW_VALUE(LLAMA_FLASH_ATTN_TYPE_DISABLED);
AW_VALUE(LLAMA_FLASH_ATTN_TYPE_ENABLED);

AW_ENUM(llama_split_mode);
AW_VALUE(LLAMA_SPLIT_MODE_NONE);
AW_VALUE(LLAMA_SPLIT_MODE_LAYER);
AW_VALUE(LLAMA_SPLIT_MODE_ROW);
AW_VALUE(LLAMA_SPLIT_MODE_TENSOR);

AW_ENUM(llama_load_mode);
AW_VALUE(LLAMA_LOAD_MODE_AUTO);
AW_VALUE(LLAMA_LOAD_MODE_NONE);
AW_VALUE(LLAMA_LOAD_MODE_MMAP);
AW_VALUE(LLAMA_LOAD_MODE_MLOCK);
AW_VALUE(LLAMA_LOAD_MODE_MMAP_MLOCK);
AW_VALUE(LLAMA_LOAD_MODE_DIRECT_IO);

AW_ENUM(llama_lazy_mode);
AW_VALUE(LLAMA_LAZY_MODE_OFF);
AW_VALUE(LLAMA_LAZY_MODE_AUTO);
AW_VALUE(LLAMA_LAZY_MODE_ON);

AW_ENUM(llama_context_type);
AW_VALUE(LLAMA_CONTEXT_TYPE_DEFAULT);
AW_VALUE(LLAMA_CONTEXT_TYPE_MTP);

// ---- 1. structs --------------------------------------------------------------------

AW_STRUCT(llama_batch);
AW_FIELD(llama_batch, n_tokens);
AW_FIELD(llama_batch, token);
AW_FIELD(llama_batch, embd);
AW_FIELD(llama_batch, pos);
AW_FIELD(llama_batch, n_seq_id);
AW_FIELD(llama_batch, seq_id);
AW_FIELD(llama_batch, logits);

AW_STRUCT(llama_model_params);
AW_FIELD_AS(llama_model_params, devices, ggml_backend_dev_t *, awsub_ggml_backend_dev_t *);
AW_FIELD_AS(llama_model_params, tensor_buft_overrides,
            const struct llama_model_tensor_buft_override *, const struct awsub_llama_model_tensor_buft_override *);
AW_FIELD(llama_model_params, n_gpu_layers);
AW_FIELD_AS(llama_model_params, split_mode, enum llama_split_mode, enum awsub_llama_split_mode);
AW_FIELD_AS(llama_model_params, load_mode, enum llama_load_mode, enum awsub_llama_load_mode);
AW_FIELD_AS(llama_model_params, lazy_mode, enum llama_lazy_mode, enum awsub_llama_lazy_mode);
AW_FIELD(llama_model_params, main_gpu);
AW_FIELD(llama_model_params, tensor_split);
AW_FIELD_AS(llama_model_params, progress_callback, llama_progress_callback, awsub_llama_progress_callback);
AW_FIELD(llama_model_params, progress_callback_user_data);
AW_FIELD_AS(llama_model_params, kv_overrides,
            const struct llama_model_kv_override *, const struct awsub_llama_model_kv_override *);
AW_FIELD(llama_model_params, vocab_only);
AW_FIELD(llama_model_params, check_tensors);
AW_FIELD(llama_model_params, use_extra_bufts);
AW_FIELD(llama_model_params, no_host);
AW_FIELD(llama_model_params, no_alloc);
AW_FIELD(llama_model_params, load_mtp);

AW_STRUCT(llama_sampler_seq_config);
AW_FIELD(llama_sampler_seq_config, seq_id);
AW_FIELD_AS(llama_sampler_seq_config, sampler, struct llama_sampler *, struct awsub_llama_sampler *);

AW_STRUCT(llama_context_params);
AW_FIELD(llama_context_params, n_ctx);
AW_FIELD(llama_context_params, n_batch);
AW_FIELD(llama_context_params, n_ubatch);
AW_FIELD(llama_context_params, n_seq_max);
AW_FIELD(llama_context_params, n_rs_seq);
AW_FIELD(llama_context_params, n_outputs_max);
AW_FIELD(llama_context_params, n_outputs_max_per_seq);
AW_FIELD(llama_context_params, n_threads);
AW_FIELD(llama_context_params, n_threads_batch);
AW_FIELD_AS(llama_context_params, ctx_type, enum llama_context_type, enum awsub_llama_context_type);
AW_FIELD_AS(llama_context_params, rope_scaling_type, enum llama_rope_scaling_type, enum awsub_llama_rope_scaling_type);
AW_FIELD_AS(llama_context_params, pooling_type, enum llama_pooling_type, enum awsub_llama_pooling_type);
AW_FIELD_AS(llama_context_params, attention_type, enum llama_attention_type, enum awsub_llama_attention_type);
AW_FIELD_AS(llama_context_params, flash_attn_type, enum llama_flash_attn_type, enum awsub_llama_flash_attn_type);
AW_FIELD(llama_context_params, rope_freq_base);
AW_FIELD(llama_context_params, rope_freq_scale);
AW_FIELD(llama_context_params, yarn_ext_factor);
AW_FIELD(llama_context_params, yarn_attn_factor);
AW_FIELD(llama_context_params, yarn_beta_fast);
AW_FIELD(llama_context_params, yarn_beta_slow);
AW_FIELD(llama_context_params, yarn_orig_ctx);
AW_FIELD_AS(llama_context_params, cb_eval, ggml_backend_sched_eval_callback, awsub_ggml_backend_sched_eval_callback);
AW_FIELD(llama_context_params, cb_eval_user_data);
AW_FIELD_AS(llama_context_params, type_k, enum ggml_type, enum awsub_ggml_type);
AW_FIELD_AS(llama_context_params, type_v, enum ggml_type, enum awsub_ggml_type);
AW_FIELD(llama_context_params, moe_cache_size);
AW_FIELD(llama_context_params, moe_cache_cpu_share);
AW_FIELD_AS(llama_context_params, abort_callback, ggml_abort_callback, awsub_ggml_abort_callback);
AW_FIELD(llama_context_params, abort_callback_data);
AW_FIELD(llama_context_params, embeddings);
AW_FIELD(llama_context_params, offload_kqv);
AW_FIELD(llama_context_params, no_perf);
AW_FIELD(llama_context_params, op_offload);
AW_FIELD(llama_context_params, swa_full);
AW_FIELD(llama_context_params, kv_unified);
AW_FIELD_AS(llama_context_params, samplers,
            struct llama_sampler_seq_config *, struct awsub_llama_sampler_seq_config *);
AW_FIELD(llama_context_params, n_samplers);
AW_FIELD_AS(llama_context_params, ctx_other, struct llama_context *, struct awsub_llama_context *);

AW_STRUCT(llama_sampler_chain_params);
AW_FIELD(llama_sampler_chain_params, no_perf);

// ---- 4. functions -------------------------------------------------------------------

AW_FUNCTION(llama_version);
AW_FUNCTION(llama_log_set);
AW_FUNCTION(llama_backend_init);
AW_FUNCTION(llama_model_default_params);
AW_FUNCTION(llama_context_default_params);
AW_FUNCTION(llama_sampler_chain_default_params);
AW_FUNCTION(llama_model_load_from_file);
AW_FUNCTION(llama_model_free);
AW_FUNCTION(llama_init_from_model);
AW_FUNCTION(llama_free);
AW_FUNCTION(llama_n_ctx);
AW_FUNCTION(llama_get_memory);
AW_FUNCTION(llama_memory_clear);
AW_FUNCTION(llama_model_get_vocab);
AW_FUNCTION(llama_set_abort_callback);
AW_FUNCTION(llama_tokenize);
AW_FUNCTION(llama_token_to_piece);
AW_FUNCTION(llama_vocab_is_eog);
AW_FUNCTION(llama_batch_get_one);
AW_FUNCTION(llama_decode);
AW_FUNCTION(llama_sampler_chain_init);
AW_FUNCTION(llama_sampler_chain_add);
AW_FUNCTION(llama_sampler_init_top_k);
AW_FUNCTION(llama_sampler_init_temp);
AW_FUNCTION(llama_sampler_init_dist);
AW_FUNCTION(llama_sampler_sample);
AW_FUNCTION(llama_sampler_free);
