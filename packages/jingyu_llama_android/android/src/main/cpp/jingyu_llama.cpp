#include "jingyu_llama.h"

#include "llama.h"

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace {

constexpr int32_t kGenericError = 1;
constexpr int32_t kInvalidArgument = 2;
constexpr int32_t kCancelled = 3;
constexpr int32_t kOutputOverflow = 4;
constexpr int32_t kBusy = 5;
constexpr uint32_t kMaxPhysicalBatch = 512;

std::mutex g_operation_mutex;
std::once_flag g_initialize_once;
std::atomic<bool> g_stop_requested{false};
llama_model* g_model = nullptr;
uint32_t g_context_size = 0;
int32_t g_threads = 0;

void discard_llama_log(ggml_log_level, const char*, void*) {}

bool stop_requested(void*) {
  return g_stop_requested.load(std::memory_order_acquire);
}

bool load_progress(float, void*) {
  return !g_stop_requested.load(std::memory_order_acquire);
}

void initialize_llama_once() {
  std::call_once(g_initialize_once, []() {
    llama_log_set(&discard_llama_log, nullptr);
    llama_backend_init();
  });
}

struct ContextDeleter {
  void operator()(llama_context* context) const {
    if (context != nullptr) llama_free(context);
  }
};

struct SamplerDeleter {
  void operator()(llama_sampler* sampler) const {
    if (sampler != nullptr) llama_sampler_free(sampler);
  }
};

using ContextPtr = std::unique_ptr<llama_context, ContextDeleter>;
using SamplerPtr = std::unique_ptr<llama_sampler, SamplerDeleter>;

int32_t decode_result(int32_t result) {
  if (result == 0) return 0;
  if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
  return kGenericError;
}

int32_t generate_locked(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens,
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written) {
  if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
  if (g_model == nullptr || g_context_size == 0 || g_threads <= 0) {
    return kInvalidArgument;
  }

  llama_context_params params = llama_context_default_params();
  params.n_ctx = g_context_size;
  params.n_batch = g_context_size;
  params.n_ubatch = std::min(g_context_size, kMaxPhysicalBatch);
  params.n_seq_max = 1;
  params.n_threads = g_threads;
  params.n_threads_batch = g_threads;
  params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
  params.abort_callback = &stop_requested;
  params.abort_callback_data = nullptr;
  params.embeddings = false;
  params.offload_kqv = false;
  params.op_offload = false;
  params.no_perf = true;

  ContextPtr context(llama_init_from_model(g_model, params));
  if (context == nullptr) return kGenericError;
  SamplerPtr sampler(llama_sampler_init_greedy());
  if (sampler == nullptr) return kGenericError;

  const llama_vocab* vocab = llama_model_get_vocab(g_model);
  if (vocab == nullptr) return kGenericError;

  // One tokenization pass over the complete prompt. Byte fallback needs at
  // most one token per input byte; 16 slots cover model-added special tokens.
  const size_t token_capacity = static_cast<size_t>(prompt_length) + 16;
  std::vector<llama_token> tokens(token_capacity);
  const int32_t token_count = llama_tokenize(
      vocab,
      reinterpret_cast<const char*>(prompt),
      static_cast<int32_t>(prompt_length),
      tokens.data(),
      static_cast<int32_t>(token_capacity),
      true,
      true);
  if (token_count <= 0) return kInvalidArgument;
  if (static_cast<size_t>(token_count) > token_capacity) return kGenericError;
  tokens.resize(static_cast<size_t>(token_count));

  if (tokens.size() >= g_context_size) return kInvalidArgument;
  const int64_t available = static_cast<int64_t>(g_context_size) -
                            static_cast<int64_t>(tokens.size());
  if (static_cast<int64_t>(max_tokens) > available) return kInvalidArgument;
  const int32_t token_limit = max_tokens;

  if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
  llama_batch prompt_batch =
      llama_batch_get_one(tokens.data(), static_cast<int32_t>(tokens.size()));
  const int32_t prompt_result = llama_decode(context.get(), prompt_batch);
  if (prompt_result != 0) return decode_result(prompt_result);

  size_t used = 0;
  for (int32_t index = 0; index < token_limit; ++index) {
    if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
    if (llama_get_logits_ith(context.get(), -1) == nullptr) {
      return kGenericError;
    }

    llama_token token = llama_sampler_sample(sampler.get(), context.get(), -1);
    if (token == LLAMA_TOKEN_NULL) return kGenericError;
    if (llama_vocab_is_eog(vocab, token)) break;

    // In this pinned C API, a negative probe is the negated required buffer
    // size, not a generic error. The second call must return the same length.
    const int32_t probe =
        llama_token_to_piece(vocab, token, nullptr, 0, 0, true);
    if (probe == std::numeric_limits<int32_t>::min()) return kGenericError;
    const int32_t required = probe < 0 ? -probe : probe;
    if (required < 0) return kGenericError;
    const size_t piece_size = static_cast<size_t>(required);
    if (piece_size > static_cast<size_t>(output_capacity) - used) {
      return kOutputOverflow;
    }
    if (piece_size > 0) {
      const int32_t piece_result = llama_token_to_piece(
          vocab,
          token,
          reinterpret_cast<char*>(output + used),
          required,
          0,
          true);
      if (piece_result != required) return kGenericError;
      used += piece_size;
    }

    if (index + 1 >= token_limit) break;
    if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
    llama_batch next_batch = llama_batch_get_one(&token, 1);
    const int32_t next_result = llama_decode(context.get(), next_batch);
    if (next_result != 0) return decode_result(next_result);
  }

  *written = static_cast<intptr_t>(used);
  return 0;
}

}  // namespace

void* jy_alloc(intptr_t size) {
  if (size <= 0) return nullptr;
  return std::malloc(static_cast<size_t>(size));
}

void jy_free(void* pointer) { std::free(pointer); }

int32_t jy_load(
    const uint8_t* path,
    intptr_t path_length,
    int32_t context_size,
    int32_t threads) {
  if (path == nullptr || path_length <= 0 || context_size <= 0 || threads <= 0) {
    return kInvalidArgument;
  }

  try {
    const std::string model_path(
        reinterpret_cast<const char*>(path), static_cast<size_t>(path_length));
    if (model_path.find('\0') != std::string::npos) return kInvalidArgument;

    g_stop_requested.store(true, std::memory_order_release);
    std::lock_guard<std::mutex> operation_lock(g_operation_mutex);
    // The operation lock joins any old generation before its model is freed.
    llama_model* old_model = g_model;
    g_model = nullptr;
    if (old_model != nullptr) llama_model_free(old_model);

    g_stop_requested.store(false, std::memory_order_release);
    initialize_llama_once();
    llama_model_params params = llama_model_default_params();
    params.n_gpu_layers = 0;
    params.progress_callback = &load_progress;
    params.progress_callback_user_data = nullptr;
    params.use_mmap = true;
    params.use_mlock = false;

    llama_model* new_model =
        llama_model_load_from_file(model_path.c_str(), params);
    if (new_model == nullptr) {
      g_context_size = 0;
      g_threads = 0;
      const bool cancelled = g_stop_requested.load(std::memory_order_acquire);
      g_stop_requested.store(false, std::memory_order_release);
      return cancelled ? kCancelled : kInvalidArgument;
    }

    g_model = new_model;
    g_context_size = static_cast<uint32_t>(context_size);
    g_threads = threads;
    g_stop_requested.store(false, std::memory_order_release);
    return 0;
  } catch (...) {
    g_stop_requested.store(false, std::memory_order_release);
    return kGenericError;
  }
}

int32_t jy_generate(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens,
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written) {
  if (written != nullptr) *written = 0;
  if (prompt == nullptr || prompt_length < 0 ||
      prompt_length > std::numeric_limits<int32_t>::max() - 16 ||
      max_tokens <= 0 || output == nullptr || output_capacity <= 0 ||
      written == nullptr) {
    return kInvalidArgument;
  }

  try {
    std::unique_lock<std::mutex> operation_lock(
        g_operation_mutex, std::try_to_lock);
    if (!operation_lock.owns_lock()) return kBusy;

    int32_t result;
    try {
      result = generate_locked(
          prompt, prompt_length, max_tokens, output, output_capacity, written);
    } catch (...) {
      result = kGenericError;
    }
    // Context and sampler have been destroyed before this point. Reset only
    // after terminal cleanup; an early stop before entry remains observable.
    g_stop_requested.store(false, std::memory_order_release);
    return result;
  } catch (...) {
    g_stop_requested.store(false, std::memory_order_release);
    return kGenericError;
  }
}

void jy_stop(void) {
  g_stop_requested.store(true, std::memory_order_release);
}

int32_t jy_unload(void) {
  try {
    g_stop_requested.store(true, std::memory_order_release);
    std::lock_guard<std::mutex> operation_lock(g_operation_mutex);
    // The lock is held until the active generation has returned and cleaned up.
    llama_model* old_model = g_model;
    g_model = nullptr;
    g_context_size = 0;
    g_threads = 0;
    if (old_model != nullptr) llama_model_free(old_model);
    g_stop_requested.store(false, std::memory_order_release);
    return 0;
  } catch (...) {
    g_stop_requested.store(false, std::memory_order_release);
    return kGenericError;
  }
}
