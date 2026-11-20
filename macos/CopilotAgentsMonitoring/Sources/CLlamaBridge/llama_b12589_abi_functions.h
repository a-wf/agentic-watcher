// Function-pointer types for every llama.cpp b12589 entry point the bridge
// resolves (MIT, Copyright (c) 2023-2026 The ggml authors; see
// THIRD_PARTY_NOTICES.md). Written only in terms of llama/ggml type names so
// it compiles both after the bridge's private subset (llama_b12589_abi.h) and,
// in the packaging-time ABI check (scripts/llama-abi-check.c), after the
// pinned framework's real llama.h, where each typedef is asserted to be
// compatible with the type of the real function. Keep the two lists (here and
// in the check) identical.

#ifndef AW_LLAMA_B12589_ABI_FUNCTIONS_H
#define AW_LLAMA_B12589_ABI_FUNCTIONS_H

typedef const char * (*aw_fn_llama_version)(void);
typedef void (*aw_fn_llama_log_set)(ggml_log_callback log_callback, void * user_data);
typedef void (*aw_fn_llama_backend_init)(void);
typedef struct llama_model_params (*aw_fn_llama_model_default_params)(void);
typedef struct llama_context_params (*aw_fn_llama_context_default_params)(void);
typedef struct llama_sampler_chain_params (*aw_fn_llama_sampler_chain_default_params)(void);
typedef struct llama_model * (*aw_fn_llama_model_load_from_file)(const char * path_model, struct llama_model_params params);
typedef void (*aw_fn_llama_model_free)(struct llama_model * model);
typedef struct llama_context * (*aw_fn_llama_init_from_model)(struct llama_model * model, struct llama_context_params params);
typedef void (*aw_fn_llama_free)(struct llama_context * ctx);
typedef uint32_t (*aw_fn_llama_n_ctx)(const struct llama_context * ctx);
typedef llama_memory_t (*aw_fn_llama_get_memory)(const struct llama_context * ctx);
typedef void (*aw_fn_llama_memory_clear)(llama_memory_t mem, bool data);
typedef const struct llama_vocab * (*aw_fn_llama_model_get_vocab)(const struct llama_model * model);
typedef void (*aw_fn_llama_set_abort_callback)(struct llama_context * ctx, ggml_abort_callback abort_callback, void * abort_callback_data);
typedef int32_t (*aw_fn_llama_tokenize)(const struct llama_vocab * vocab, const char * text, int32_t text_len,
                                        llama_token * tokens, int32_t n_tokens_max, bool add_special, bool parse_special);
typedef int32_t (*aw_fn_llama_token_to_piece)(const struct llama_vocab * vocab, llama_token token, char * buf,
                                              int32_t length, int32_t lstrip, bool special);
typedef bool (*aw_fn_llama_vocab_is_eog)(const struct llama_vocab * vocab, llama_token token);
typedef struct llama_batch (*aw_fn_llama_batch_get_one)(llama_token * tokens, int32_t n_tokens);
typedef int32_t (*aw_fn_llama_decode)(struct llama_context * ctx, struct llama_batch batch);
typedef struct llama_sampler * (*aw_fn_llama_sampler_chain_init)(struct llama_sampler_chain_params params);
typedef void (*aw_fn_llama_sampler_chain_add)(struct llama_sampler * chain, struct llama_sampler * smpl);
typedef struct llama_sampler * (*aw_fn_llama_sampler_init_top_k)(int32_t k);
typedef struct llama_sampler * (*aw_fn_llama_sampler_init_temp)(float t);
typedef struct llama_sampler * (*aw_fn_llama_sampler_init_dist)(uint32_t seed);
typedef llama_token (*aw_fn_llama_sampler_sample)(struct llama_sampler * smpl, struct llama_context * ctx, int32_t idx);
typedef void (*aw_fn_llama_sampler_free)(struct llama_sampler * smpl);

#endif // AW_LLAMA_B12589_ABI_FUNCTIONS_H
