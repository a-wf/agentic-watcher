// See AWLlamaBridge.h. The only code that touches the llama.cpp ABI; it uses the
// private, pinned declaration subset in llama_b12589_abi.h.

#include "AWLlamaBridge.h"
#include "llama_b12589_abi.h"
#include "llama_b12589_abi_functions.h"

#include <crt_externs.h>
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct aw_llama_cancel {
    atomic_bool requested;
};

struct aw_llama_session {
    struct llama_model * model;
    struct llama_context * ctx;
    const struct llama_vocab * vocab;
    uint32_t n_ctx;
};

static struct {
    aw_fn_llama_version llama_version;
    aw_fn_llama_log_set llama_log_set;
    aw_fn_llama_backend_init llama_backend_init;
    aw_fn_llama_model_default_params llama_model_default_params;
    aw_fn_llama_context_default_params llama_context_default_params;
    aw_fn_llama_sampler_chain_default_params llama_sampler_chain_default_params;
    aw_fn_llama_model_load_from_file llama_model_load_from_file;
    aw_fn_llama_model_free llama_model_free;
    aw_fn_llama_init_from_model llama_init_from_model;
    aw_fn_llama_free llama_free;
    aw_fn_llama_n_ctx llama_n_ctx;
    aw_fn_llama_get_memory llama_get_memory;
    aw_fn_llama_memory_clear llama_memory_clear;
    aw_fn_llama_model_get_vocab llama_model_get_vocab;
    aw_fn_llama_set_abort_callback llama_set_abort_callback;
    aw_fn_llama_tokenize llama_tokenize;
    aw_fn_llama_token_to_piece llama_token_to_piece;
    aw_fn_llama_vocab_is_eog llama_vocab_is_eog;
    aw_fn_llama_batch_get_one llama_batch_get_one;
    aw_fn_llama_decode llama_decode;
    aw_fn_llama_sampler_chain_init llama_sampler_chain_init;
    aw_fn_llama_sampler_chain_add llama_sampler_chain_add;
    aw_fn_llama_sampler_init_top_k llama_sampler_init_top_k;
    aw_fn_llama_sampler_init_temp llama_sampler_init_temp;
    aw_fn_llama_sampler_init_dist llama_sampler_init_dist;
    aw_fn_llama_sampler_sample llama_sampler_sample;
    aw_fn_llama_sampler_free llama_sampler_free;
} g_fn;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_attempted = false;
static aw_llama_status g_status = AW_LLAMA_ERR_NOT_OPEN;
static atomic_bool g_open = false;

static const char k_runtime_suffix[] = "/Frameworks/llama.framework/Versions/A/llama";

// Upper bounds independent of the Swift caller.
enum {
    AW_MAX_THREADS = 16,
    AW_MIN_CTX = 256,
    AW_MAX_CTX = 8192,
    AW_MAX_PROMPT_BYTES = 16384,
    AW_MAX_NEW_TOKENS = 256,
    AW_PIECE_BYTES = 128,
};

// MARK: - Callbacks

static void aw_silent_log(enum ggml_log_level level, const char * text, void * user_data) {
    (void)level;
    (void)text;
    (void)user_data;
}

static bool aw_abort_requested(void * data) {
    aw_llama_cancel * cancel = (aw_llama_cancel *)data;
    return cancel == NULL || atomic_load_explicit(&cancel->requested, memory_order_acquire);
}

static bool aw_load_progress(float progress, void * data) {
    (void)progress;
    return !aw_abort_requested(data); // false aborts the load
}

// MARK: - Runtime

aw_llama_status aw_llama_runtime_path(char * buffer, size_t capacity) {
    if (buffer == NULL || capacity == 0) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    buffer[0] = '\0';
    char raw[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &size) != 0) {
        return AW_LLAMA_ERR_PATH;
    }
    char resolved[PATH_MAX];
    if (realpath(raw, resolved) == NULL) {
        return AW_LLAMA_ERR_PATH;
    }
    // <bundle>/Contents/MacOS/<executable>
    char * name = strrchr(resolved, '/');
    if (name == NULL || name == resolved) {
        return AW_LLAMA_ERR_PATH;
    }
    *name = '\0';
    char * macos = strrchr(resolved, '/');
    if (macos == NULL || strcmp(macos, "/MacOS") != 0) {
        return AW_LLAMA_ERR_PATH;
    }
    *macos = '\0';
    char * contents = strrchr(resolved, '/');
    if (contents == NULL || contents == resolved || strcmp(contents, "/Contents") != 0) {
        return AW_LLAMA_ERR_PATH;
    }
    int written = snprintf(buffer, capacity, "%s%s", resolved, k_runtime_suffix);
    if (written < 0 || (size_t)written >= capacity) {
        buffer[0] = '\0';
        return AW_LLAMA_ERR_PATH;
    }
    return AW_LLAMA_OK;
}

static bool aw_has_dyld_environment(void) {
    // _NSGetEnviron: `environ` is not linkable from bundles (e.g. test hosts).
    char *** environment = _NSGetEnviron();
    if (environment == NULL) {
        return true; // unknown: refuse
    }
    for (char ** entry = *environment; entry != NULL && *entry != NULL; ++entry) {
        if (strncmp(*entry, "DYLD_", 5) == 0) {
            return true;
        }
    }
    return false;
}

static bool aw_symbol_in_image(const void * symbol, const char * expected_path, const void * expected_base) {
    Dl_info info;
    if (symbol == NULL || dladdr(symbol, &info) == 0 || info.dli_fname == NULL) {
        return false;
    }
    if (expected_base != NULL && info.dli_fbase != expected_base) {
        return false;
    }
    char loaded[PATH_MAX];
    return realpath(info.dli_fname, loaded) != NULL && strcmp(loaded, expected_path) == 0;
}

#define AW_RESOLVE(handle, name)                                     \
    do {                                                             \
        g_fn.name = (aw_fn_##name)dlsym((handle), #name);            \
        if (g_fn.name == NULL) {                                     \
            return AW_LLAMA_ERR_SYMBOL;                              \
        }                                                            \
    } while (0)

static aw_llama_status aw_open_locked(void) {
    // dyld honours DYLD_* overrides even for absolute framework paths.
    if (aw_has_dyld_environment()) {
        return AW_LLAMA_ERR_ENVIRONMENT;
    }
    char path[PATH_MAX];
    aw_llama_status status = aw_llama_runtime_path(path, sizeof(path));
    if (status != AW_LLAMA_OK) {
        return status;
    }
    // RTLD_FIRST: dlsym only searches this image, never its dependencies.
    void * handle = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (handle == NULL) {
        return AW_LLAMA_ERR_OPEN;
    }
    AW_RESOLVE(handle, llama_version);
    AW_RESOLVE(handle, llama_log_set);
    AW_RESOLVE(handle, llama_backend_init);
    AW_RESOLVE(handle, llama_model_default_params);
    AW_RESOLVE(handle, llama_context_default_params);
    AW_RESOLVE(handle, llama_sampler_chain_default_params);
    AW_RESOLVE(handle, llama_model_load_from_file);
    AW_RESOLVE(handle, llama_model_free);
    AW_RESOLVE(handle, llama_init_from_model);
    AW_RESOLVE(handle, llama_free);
    AW_RESOLVE(handle, llama_n_ctx);
    AW_RESOLVE(handle, llama_get_memory);
    AW_RESOLVE(handle, llama_memory_clear);
    AW_RESOLVE(handle, llama_model_get_vocab);
    AW_RESOLVE(handle, llama_set_abort_callback);
    AW_RESOLVE(handle, llama_tokenize);
    AW_RESOLVE(handle, llama_token_to_piece);
    AW_RESOLVE(handle, llama_vocab_is_eog);
    AW_RESOLVE(handle, llama_batch_get_one);
    AW_RESOLVE(handle, llama_decode);
    AW_RESOLVE(handle, llama_sampler_chain_init);
    AW_RESOLVE(handle, llama_sampler_chain_add);
    AW_RESOLVE(handle, llama_sampler_init_top_k);
    AW_RESOLVE(handle, llama_sampler_init_temp);
    AW_RESOLVE(handle, llama_sampler_init_dist);
    AW_RESOLVE(handle, llama_sampler_sample);
    AW_RESOLVE(handle, llama_sampler_free);

    // Every entry point must come from the one image at the exact path.
    Dl_info first;
    if (dladdr((const void *)g_fn.llama_backend_init, &first) == 0 || first.dli_fbase == NULL ||
        !aw_symbol_in_image((const void *)g_fn.llama_backend_init, path, NULL) ||
        !aw_symbol_in_image((const void *)g_fn.llama_model_load_from_file, path, first.dli_fbase) ||
        !aw_symbol_in_image((const void *)g_fn.llama_decode, path, first.dli_fbase) ||
        !aw_symbol_in_image((const void *)g_fn.llama_sampler_sample, path, first.dli_fbase) ||
        !aw_symbol_in_image((const void *)g_fn.llama_log_set, path, first.dli_fbase)) {
        return AW_LLAMA_ERR_IMAGE;
    }
    // Silence llama/ggml logging before any work (no prompt or model text).
    g_fn.llama_log_set(aw_silent_log, NULL);
    g_fn.llama_backend_init();
    return AW_LLAMA_OK;
}

aw_llama_status aw_llama_runtime_open(void) {
    pthread_mutex_lock(&g_lock);
    if (!g_attempted) {
        g_attempted = true;
        g_status = aw_open_locked();
        if (g_status == AW_LLAMA_OK) {
            atomic_store(&g_open, true);
        }
    }
    aw_llama_status status = g_status;
    pthread_mutex_unlock(&g_lock);
    return status;
}

// MARK: - Cancellation

aw_llama_cancel * aw_llama_cancel_create(void) {
    aw_llama_cancel * cancel = calloc(1, sizeof(*cancel));
    if (cancel != NULL) {
        atomic_init(&cancel->requested, false);
    }
    return cancel;
}

void aw_llama_cancel_request(aw_llama_cancel * cancel) {
    if (cancel != NULL) {
        atomic_store_explicit(&cancel->requested, true, memory_order_release);
    }
}

bool aw_llama_cancel_is_requested(const aw_llama_cancel * cancel) {
    return aw_abort_requested((void *)cancel);
}

void aw_llama_cancel_free(aw_llama_cancel * cancel) {
    free(cancel);
}

// MARK: - Sessions

aw_llama_status aw_llama_session_load(
    const char * model_path, int32_t n_threads, uint32_t n_ctx,
    aw_llama_cancel * cancel, aw_llama_session ** out_session) {
    if (out_session == NULL) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    *out_session = NULL;
    if (model_path == NULL || model_path[0] != '/' || cancel == NULL ||
        n_threads < 1 || n_threads > AW_MAX_THREADS || n_ctx < AW_MIN_CTX || n_ctx > AW_MAX_CTX) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    if (!atomic_load(&g_open)) {
        return AW_LLAMA_ERR_NOT_OPEN;
    }
    if (aw_abort_requested(cancel)) {
        return AW_LLAMA_ERR_CANCELLED;
    }

    struct llama_model_params model_params = g_fn.llama_model_default_params();
    ggml_backend_dev_t no_devices[1] = { NULL }; // empty list: no GPU devices
    model_params.devices = no_devices;
    model_params.tensor_buft_overrides = NULL;
    model_params.n_gpu_layers = 0;
    model_params.split_mode = LLAMA_SPLIT_MODE_NONE;
    model_params.load_mode = LLAMA_LOAD_MODE_MMAP;
    model_params.main_gpu = 0;
    model_params.tensor_split = NULL;
    model_params.progress_callback = aw_load_progress;
    model_params.progress_callback_user_data = cancel;
    model_params.kv_overrides = NULL;
    model_params.vocab_only = false;
    model_params.use_extra_bufts = false; // keep weights file-backed (no repacked copy)
    model_params.no_alloc = false;
    model_params.load_mtp = false;

    struct llama_model * model = g_fn.llama_model_load_from_file(model_path, model_params);
    if (model == NULL) {
        return aw_abort_requested(cancel) ? AW_LLAMA_ERR_CANCELLED : AW_LLAMA_ERR_LOAD;
    }
    if (aw_abort_requested(cancel)) {
        g_fn.llama_model_free(model);
        return AW_LLAMA_ERR_CANCELLED;
    }

    struct llama_context_params context_params = g_fn.llama_context_default_params();
    context_params.n_ctx = n_ctx;
    context_params.n_batch = n_ctx;
    context_params.n_ubatch = n_ctx < 512 ? n_ctx : 512;
    context_params.n_seq_max = 1;
    context_params.n_threads = n_threads;
    context_params.n_threads_batch = n_threads;
    context_params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
    context_params.cb_eval = NULL;
    context_params.cb_eval_user_data = NULL;
    context_params.abort_callback = NULL;
    context_params.abort_callback_data = NULL;
    context_params.embeddings = false;
    context_params.offload_kqv = false;
    context_params.no_perf = true;
    context_params.op_offload = false;
    context_params.samplers = NULL;
    context_params.n_samplers = 0;
    context_params.ctx_other = NULL;

    struct llama_context * ctx = g_fn.llama_init_from_model(model, context_params);
    if (ctx == NULL) {
        g_fn.llama_model_free(model);
        return AW_LLAMA_ERR_CONTEXT;
    }
    const struct llama_vocab * vocab = g_fn.llama_model_get_vocab(model);
    aw_llama_session * session = calloc(1, sizeof(*session));
    if (vocab == NULL || session == NULL) {
        free(session);
        g_fn.llama_free(ctx);
        g_fn.llama_model_free(model);
        return vocab == NULL ? AW_LLAMA_ERR_CONTEXT : AW_LLAMA_ERR_MEMORY;
    }
    session->model = model;
    session->ctx = ctx;
    session->vocab = vocab;
    session->n_ctx = g_fn.llama_n_ctx(ctx);
    *out_session = session;
    return AW_LLAMA_OK;
}

aw_llama_status aw_llama_session_generate(
    aw_llama_session * session, const char * prompt, int32_t prompt_bytes,
    int32_t max_prompt_tokens, int32_t max_new_tokens,
    float temperature, int32_t top_k, uint32_t seed,
    aw_llama_cancel * cancel, char * output, int32_t output_capacity, int32_t * output_length) {
    if (output_length == NULL) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    *output_length = 0;
    if (session == NULL || prompt == NULL || prompt_bytes <= 0 || prompt_bytes > AW_MAX_PROMPT_BYTES ||
        max_prompt_tokens < 1 || max_new_tokens < 1 || max_new_tokens > AW_MAX_NEW_TOKENS ||
        !(temperature > 0.0f && temperature <= 2.0f) || top_k < 1 || cancel == NULL ||
        output == NULL || output_capacity < 1) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    if (!atomic_load(&g_open)) {
        return AW_LLAMA_ERR_NOT_OPEN;
    }
    if ((uint64_t)max_prompt_tokens + (uint64_t)max_new_tokens > (uint64_t)session->n_ctx) {
        return AW_LLAMA_ERR_ARGUMENT;
    }
    if (aw_abort_requested(cancel)) {
        return AW_LLAMA_ERR_CANCELLED;
    }

    llama_token * tokens = malloc(sizeof(llama_token) * (size_t)max_prompt_tokens);
    if (tokens == NULL) {
        return AW_LLAMA_ERR_MEMORY;
    }
    struct llama_sampler * chain = NULL;
    struct llama_sampler * stages[3] = { NULL, NULL, NULL };
    aw_llama_status status = AW_LLAMA_OK;
    int32_t used = 0;
    int32_t rc = 0;

    g_fn.llama_memory_clear(g_fn.llama_get_memory(session->ctx), true);
    g_fn.llama_set_abort_callback(session->ctx, aw_abort_requested, cancel);

    int32_t count = g_fn.llama_tokenize(session->vocab, prompt, prompt_bytes, tokens, max_prompt_tokens, true, true);
    if (count < 0) {
        status = AW_LLAMA_ERR_PROMPT_TOO_LONG;
        goto done;
    }
    if (count == 0) {
        status = AW_LLAMA_ERR_TOKENIZE;
        goto done;
    }
    rc = g_fn.llama_decode(session->ctx, g_fn.llama_batch_get_one(tokens, count));
    if (rc == 2 || aw_abort_requested(cancel)) {
        status = AW_LLAMA_ERR_CANCELLED;
        goto done;
    }
    if (rc != 0) {
        status = AW_LLAMA_ERR_DECODE;
        goto done;
    }

    chain = g_fn.llama_sampler_chain_init(g_fn.llama_sampler_chain_default_params());
    if (chain == NULL) {
        status = AW_LLAMA_ERR_SAMPLER;
        goto done;
    }
    stages[0] = g_fn.llama_sampler_init_top_k(top_k);
    stages[1] = g_fn.llama_sampler_init_temp(temperature);
    stages[2] = g_fn.llama_sampler_init_dist(seed);
    for (int i = 0; i < 3; ++i) {
        if (stages[i] == NULL) {
            for (int j = i + 1; j < 3; ++j) {
                if (stages[j] != NULL) {
                    g_fn.llama_sampler_free(stages[j]);
                }
            }
            status = AW_LLAMA_ERR_SAMPLER;
            goto done;
        }
        g_fn.llama_sampler_chain_add(chain, stages[i]); // owned by the chain
    }

    for (int32_t index = 0; index < max_new_tokens; ++index) {
        if (aw_abort_requested(cancel)) {
            status = AW_LLAMA_ERR_CANCELLED;
            goto done;
        }
        llama_token token = g_fn.llama_sampler_sample(chain, session->ctx, -1);
        if (g_fn.llama_vocab_is_eog(session->vocab, token)) {
            break;
        }
        char piece[AW_PIECE_BYTES];
        int32_t length = g_fn.llama_token_to_piece(session->vocab, token, piece, (int32_t)sizeof(piece), 0, false);
        if (length < 0 || length > output_capacity - used) {
            status = AW_LLAMA_ERR_OUTPUT_TOO_LONG;
            goto done;
        }
        memcpy(output + used, piece, (size_t)length);
        used += length;
        if (index + 1 == max_new_tokens) {
            break; // the budget is spent; no need to evaluate this token
        }
        llama_token next = token;
        rc = g_fn.llama_decode(session->ctx, g_fn.llama_batch_get_one(&next, 1));
        if (rc == 2 || aw_abort_requested(cancel)) {
            status = AW_LLAMA_ERR_CANCELLED;
            goto done;
        }
        if (rc != 0) {
            status = AW_LLAMA_ERR_DECODE;
            goto done;
        }
    }

done:
    if (chain != NULL) {
        g_fn.llama_sampler_free(chain);
    }
    g_fn.llama_set_abort_callback(session->ctx, NULL, NULL);
    g_fn.llama_memory_clear(g_fn.llama_get_memory(session->ctx), true);
    free(tokens);
    *output_length = status == AW_LLAMA_OK ? used : 0;
    return status;
}

void aw_llama_session_free(aw_llama_session * session) {
    if (session == NULL) {
        return;
    }
    if (atomic_load(&g_open)) {
        if (session->ctx != NULL) {
            g_fn.llama_free(session->ctx);
        }
        if (session->model != NULL) {
            g_fn.llama_model_free(session->model);
        }
    }
    free(session);
}
