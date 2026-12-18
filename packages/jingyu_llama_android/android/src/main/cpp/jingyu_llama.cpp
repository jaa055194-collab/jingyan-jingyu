#include "jingyu_llama.h"

#include "llama.h"

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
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

// State of one pull-style generation started by jy_generate_begin().
// Every field is only read or written while g_operation_mutex is held for
// the duration of a single begin/next/end call. The state itself survives
// between calls; it is released by jy_generate_end(), by jy_load()/jy_unload()
// or by an error/cancel reported through jy_generate_next().
struct StreamState {
  ContextPtr context;
  SamplerPtr sampler;
  const llama_vocab* vocab = nullptr;
  int32_t token_limit = 0;
  int32_t sampled = 0;
  // Raw token bytes not yet copied out. A token piece can be larger than the
  // caller's output capacity, so the remainder is retained here and flushed
  // by later jy_generate_next() calls without splitting or dropping bytes.
  std::string pending;
  size_t pending_offset = 0;
  // No more tokens will be sampled (EOG or token limit). Pending bytes may
  // still need to be flushed.
  bool finished = false;
  // Cancelled or failed. Pending bytes are dropped and terminal_code is
  // reported by this and every further jy_generate_next() call.
  bool terminal = false;
  int32_t terminal_code = 0;
};

// Serializes model lifecycle and generation. The lock is held for the whole
// duration of jy_load/jy_unload/jy_generate and for each individual
// jy_generate_begin/jy_generate_next/jy_generate_end call, but never across
// pull calls. jy_stop() never takes it.
std::mutex g_operation_mutex;
std::once_flag g_initialize_once;
std::atomic<bool> g_stop_requested{false};
llama_model* g_model = nullptr;
uint32_t g_context_size = 0;
int32_t g_threads = 0;
// Active pull-style generation, or nullptr. Guarded by g_operation_mutex.
std::unique_ptr<StreamState> g_stream;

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

int32_t decode_result(int32_t result) {
  if (result == 0) return 0;
  if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
  return kGenericError;
}

// Converts one non-EOG token into raw bytes. Returns 0 on success or
// kGenericError; out is cleared first and holds no partial piece on failure.
int32_t append_token_piece(
    const llama_vocab* vocab,
    llama_token token,
    std::string* out) {
  out->clear();
  // In this pinned C API, a negative probe is the negated required buffer
  // size, not a generic error. The second call must return the same length.
  const int32_t probe =
      llama_token_to_piece(vocab, token, nullptr, 0, 0, true);
  if (probe == std::numeric_limits<int32_t>::min()) return kGenericError;
  const int32_t required = probe < 0 ? -probe : probe;
  if (required < 0) return kGenericError;
  if (required == 0) return 0;
  out->resize(static_cast<size_t>(required));
  const int32_t piece_result = llama_token_to_piece(
      vocab, token, out->data(), required, 0, true);
  if (piece_result != required) {
    out->clear();
    return kGenericError;
  }
  return 0;
}

struct PreparedGeneration {
  ContextPtr context;
  SamplerPtr sampler;
  const llama_vocab* vocab = nullptr;
  int32_t token_limit = 0;
};

// Allocates a fresh context and greedy sampler, tokenizes the complete prompt
// bytes once with explicit lengths, rejects requests that cannot fit in the
// configured context and decodes the prompt. The caller must hold
// g_operation_mutex. Nothing is retained on failure.
int32_t prepare_generation_locked(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens,
    PreparedGeneration* prepared) {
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

  if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
  llama_batch prompt_batch =
      llama_batch_get_one(tokens.data(), static_cast<int32_t>(tokens.size()));
  const int32_t prompt_result = llama_decode(context.get(), prompt_batch);
  if (prompt_result != 0) return decode_result(prompt_result);

  prepared->context = std::move(context);
  prepared->sampler = std::move(sampler);
  prepared->vocab = vocab;
  prepared->token_limit = max_tokens;
  return 0;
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

  PreparedGeneration prepared;
  const int32_t prepared_code =
      prepare_generation_locked(prompt, prompt_length, max_tokens, &prepared);
  if (prepared_code != 0) return prepared_code;

  size_t used = 0;
  for (int32_t index = 0; index < prepared.token_limit; ++index) {
    if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
    if (llama_get_logits_ith(prepared.context.get(), -1) == nullptr) {
      return kGenericError;
    }

    llama_token token =
        llama_sampler_sample(prepared.sampler.get(), prepared.context.get(), -1);
    if (token == LLAMA_TOKEN_NULL) return kGenericError;
    if (llama_vocab_is_eog(prepared.vocab, token)) break;

    std::string piece;
    if (append_token_piece(prepared.vocab, token, &piece) != 0) {
      return kGenericError;
    }
    const size_t piece_size = piece.size();
    if (piece_size > static_cast<size_t>(output_capacity) - used) {
      return kOutputOverflow;
    }
    if (piece_size > 0) {
      std::memcpy(output + used, piece.data(), piece_size);
      used += piece_size;
    }

    if (index + 1 >= prepared.token_limit) break;
    if (g_stop_requested.load(std::memory_order_acquire)) return kCancelled;
    llama_batch next_batch = llama_batch_get_one(&token, 1);
    const int32_t next_result = llama_decode(prepared.context.get(), next_batch);
    if (next_result != 0) return decode_result(next_result);
  }

  *written = static_cast<intptr_t>(used);
  return 0;
}

// Produces the next bounded raw-byte chunk of the active pull-style stream.
// One call advances at most until a token piece (or the remainder of a piece
// larger than the capacity) has been copied. The caller holds
// g_operation_mutex.
int32_t stream_next_locked(
    StreamState& stream,
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written,
    int32_t* done) {
  if (stream.terminal) {
    *written = 0;
    *done = 1;
    return stream.terminal_code;
  }
  if (g_stop_requested.load(std::memory_order_acquire)) {
    stream.terminal = true;
    stream.terminal_code = kCancelled;
    stream.finished = true;
    stream.pending.clear();
    stream.pending_offset = 0;
    *written = 0;
    *done = 1;
    return kCancelled;
  }

  while (!stream.finished && stream.pending_offset >= stream.pending.size()) {
    if (g_stop_requested.load(std::memory_order_acquire)) {
      stream.terminal = true;
      stream.terminal_code = kCancelled;
      stream.finished = true;
      break;
    }
    if (stream.sampled >= stream.token_limit) {
      stream.finished = true;
      break;
    }
    if (llama_get_logits_ith(stream.context.get(), -1) == nullptr) {
      stream.terminal = true;
      stream.terminal_code = kGenericError;
      stream.finished = true;
      break;
    }

    llama_token token =
        llama_sampler_sample(stream.sampler.get(), stream.context.get(), -1);
    if (token == LLAMA_TOKEN_NULL) {
      stream.terminal = true;
      stream.terminal_code = kGenericError;
      stream.finished = true;
      break;
    }
    if (llama_vocab_is_eog(stream.vocab, token)) {
      stream.finished = true;
      break;
    }

    const int32_t piece_code =
        append_token_piece(stream.vocab, token, &stream.pending);
    stream.pending_offset = 0;
    if (piece_code != 0) {
      stream.terminal = true;
      stream.terminal_code = piece_code;
      stream.finished = true;
      break;
    }
    ++stream.sampled;
    if (stream.sampled >= stream.token_limit) {
      // The final token must not be fed back into the context; its bytes are
      // still flushed by later calls.
      stream.finished = true;
      break;
    }

    llama_batch next_batch = llama_batch_get_one(&token, 1);
    const int32_t next_result = llama_decode(stream.context.get(), next_batch);
    if (next_result != 0) {
      stream.terminal = true;
      stream.terminal_code = decode_result(next_result);
      stream.finished = true;
      stream.pending.clear();
      stream.pending_offset = 0;
      break;
    }
  }

  if (stream.terminal) {
    stream.pending.clear();
    stream.pending_offset = 0;
    stream.finished = true;
    *written = 0;
    *done = 1;
    return stream.terminal_code;
  }

  const size_t remaining = stream.pending.size() - stream.pending_offset;
  const size_t count =
      std::min(static_cast<size_t>(output_capacity), remaining);
  if (count > 0) {
    std::memcpy(output, stream.pending.data() + stream.pending_offset, count);
  }
  stream.pending_offset += count;
  if (stream.pending_offset >= stream.pending.size()) {
    stream.pending.clear();
    stream.pending_offset = 0;
    *done = stream.finished ? 1 : 0;
  } else {
    // The token piece did not fit in this chunk; keep the remainder.
    *done = 0;
  }
  *written = static_cast<intptr_t>(count);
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
    // The operation lock joins any old generation (or in-flight pull call).
    // A pull-style stream is cancelled and its context released before the
    // old model is freed.
    g_stream.reset();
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
    // A pull-style stream owns the runtime between its calls.
    if (g_stream != nullptr) return kBusy;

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

int32_t jy_generate_begin(
    const uint8_t* prompt,
    intptr_t prompt_length,
    int32_t max_tokens) {
  if (prompt == nullptr || prompt_length < 0 ||
      prompt_length > std::numeric_limits<int32_t>::max() - 16 ||
      max_tokens <= 0) {
    return kInvalidArgument;
  }

  try {
    std::unique_lock<std::mutex> operation_lock(
        g_operation_mutex, std::try_to_lock);
    if (!operation_lock.owns_lock()) return kBusy;
    if (g_stream != nullptr) return kBusy;
    if (g_stop_requested.load(std::memory_order_acquire)) {
      // A stop armed while no stream is active cancels this begin once and is
      // then cleared, so it cannot poison a later generation.
      g_stop_requested.store(false, std::memory_order_release);
      return kCancelled;
    }
    if (g_model == nullptr || g_context_size == 0 || g_threads <= 0) {
      return kInvalidArgument;
    }

    try {
      PreparedGeneration prepared;
      const int32_t prepared_code =
          prepare_generation_locked(prompt, prompt_length, max_tokens, &prepared);
      if (prepared_code != 0) {
        // The begin never became active (cancelled, invalid, or failed), so a
        // stop armed concurrently must not leak into the next generation.
        g_stop_requested.store(false, std::memory_order_release);
        return prepared_code;
      }
      auto stream = std::make_unique<StreamState>();
      stream->context = std::move(prepared.context);
      stream->sampler = std::move(prepared.sampler);
      stream->vocab = prepared.vocab;
      stream->token_limit = prepared.token_limit;
      g_stream = std::move(stream);
      return 0;
    } catch (...) {
      g_stop_requested.store(false, std::memory_order_release);
      return kGenericError;
    }
  } catch (...) {
    g_stop_requested.store(false, std::memory_order_release);
    return kGenericError;
  }
}

int32_t jy_generate_next(
    uint8_t* output,
    intptr_t output_capacity,
    intptr_t* written,
    int32_t* done) {
  if (written != nullptr) *written = 0;
  if (done != nullptr) *done = 1;
  if (output == nullptr || output_capacity <= 0 || written == nullptr ||
      done == nullptr) {
    return kInvalidArgument;
  }

  try {
    std::unique_lock<std::mutex> operation_lock(
        g_operation_mutex, std::try_to_lock);
    if (!operation_lock.owns_lock()) return kBusy;
    if (g_stream == nullptr) return kInvalidArgument;

    *written = 0;
    *done = 0;
    try {
      return stream_next_locked(
          *g_stream, output, output_capacity, written, done);
    } catch (...) {
      // Keep the generation terminally failed so later calls report the same
      // sanitized code instead of resuming from an unknown token position.
      g_stream->terminal = true;
      g_stream->terminal_code = kGenericError;
      g_stream->finished = true;
      g_stream->pending.clear();
      g_stream->pending_offset = 0;
      *written = 0;
      *done = 1;
      return kGenericError;
    }
  } catch (...) {
    if (written != nullptr) *written = 0;
    if (done != nullptr) *done = 1;
    return kGenericError;
  }
}

int32_t jy_generate_end(void) {
  try {
    std::unique_lock<std::mutex> operation_lock(
        g_operation_mutex, std::try_to_lock);
    if (!operation_lock.owns_lock()) {
      // An in-flight begin/next (or other runtime call) holds the lock.
      // Cancel it through the atomic stop flag, then join it before the
      // generation state is released.
      g_stop_requested.store(true, std::memory_order_release);
      operation_lock.lock();
    }
    g_stream.reset();
    // A finished or cancelled generation never leaves cancellation armed for
    // the next generation.
    g_stop_requested.store(false, std::memory_order_release);
    return 0;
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
    // The lock is held until the active generation (or in-flight pull call)
    // has returned. A pull-style stream is cancelled and its context released
    // before the model is freed.
    g_stream.reset();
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
