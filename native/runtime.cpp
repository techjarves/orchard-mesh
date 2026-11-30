#include "llama.h"
#include "ggml-backend.h"
#include "ggml-rpc.h"
#include "gguf.h"

#include <algorithm>
#include <atomic>
#include <cstring>
#include <cstdlib>
#include <fstream>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif
#endif

#if defined(_WIN32)
#define EXPORT extern "C" __declspec(dllexport)
#else
#define EXPORT extern "C" __attribute__((visibility("default")))
#endif

void mesh_set_bridge_token(const std::string & endpoint, const char * token);
std::shared_ptr<void> mesh_pin_bridge(const std::string & endpoint);
int mesh_serve_rpc(int port, const char * token, const char * cache, ggml_backend_dev_t device, int threads);

using report_fn = void (*)(int, const char *, int);
static std::atomic<bool> cancelled{false};

static ggml_backend_dev_t local_device() {
    auto device = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_GPU);
    if (!device) {
        device = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_IGPU);
    }
    return device ? device : ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU);
}

EXPORT const char * orchard_device() {
    auto device = local_device();
    return device ? ggml_backend_dev_name(device) : "Unavailable";
}

EXPORT uint64_t orchard_available_memory() {
    auto device = local_device();
    if (!device) {
        return 0;
    }
    size_t available = 0, total = 0;
    ggml_backend_dev_memory(device, &available, &total);
#if defined(__ANDROID__)
    std::ifstream stats("/proc/meminfo");
    for (std::string name; stats >> name;) {
        if (name == "MemAvailable:") {
            uint64_t kib = 0;
            if (stats >> kib) available = std::min(uint64_t(available), kib * 1024);
            break;
        }
        std::string line;
        std::getline(stats, line);
    }
#endif
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    const auto app_available = os_proc_available_memory();
    available = available == 0 ? app_available : std::min(available, app_available);
#endif
    return available;
}

EXPORT int64_t orchard_free_disk(const char * directory) {
    std::error_code error;
    const auto space = std::filesystem::space(std::filesystem::u8path(directory), error);
    return error ? -1 : int64_t(space.available);
}

static uint64_t model_uint(const gguf_context * model, const std::string & key) {
    const auto index = gguf_find_key(model, key.c_str());
    if (index < 0) {
        return 0;
    }
    switch (gguf_get_kv_type(model, index)) {
        case GGUF_TYPE_UINT16: return gguf_get_val_u16(model, index);
        case GGUF_TYPE_UINT32: return gguf_get_val_u32(model, index);
        case GGUF_TYPE_UINT64: return gguf_get_val_u64(model, index);
        default: return 0;
    }
}

EXPORT int orchard_model_info(const char * path, uint64_t * layer_bytes, int capacity,
                             uint64_t * info, char * architecture, int architecture_size) {
    try {
        std::unique_ptr<gguf_context, decltype(&gguf_free)> ctx(
            gguf_init_from_file(path, {true, nullptr}), gguf_free);
        if (!ctx) {
            return -1;
        }
        const auto * model = ctx.get();
        const auto arch_id = gguf_find_key(model, "general.architecture");
        if (arch_id < 0 || gguf_get_kv_type(model, arch_id) != GGUF_TYPE_STRING) {
            return -1;
        }
        std::string arch = gguf_get_val_str(model, arch_id);
        const auto layers = model_uint(model, arch + ".block_count");
        if (layers == 0 || layers > uint64_t(capacity) || arch.size() >= size_t(architecture_size)) {
            return -1;
        }
        std::memcpy(architecture, arch.c_str(), arch.size() + 1);
        const auto split_count = model_uint(model, "split.count");
        info[0] = split_count;
        const auto vocab = gguf_find_key(model, "tokenizer.ggml.tokens");
        info[1] = vocab >= 0 && gguf_get_kv_type(model, vocab) == GGUF_TYPE_ARRAY
            ? gguf_get_arr_n(model, vocab) : 0;
        const auto heads = model_uint(model, arch + ".attention.head_count");
        const auto kv_heads = model_uint(model, arch + ".attention.head_count_kv");
        const auto embedding = model_uint(model, arch + ".embedding_length");
        auto key = model_uint(model, arch + ".attention.key_length");
        auto value = model_uint(model, arch + ".attention.value_length");
        if (key == 0 && heads != 0) key = embedding / heads;
        if (value == 0 && heads != 0) value = embedding / heads;
        const auto effective_heads = kv_heads == 0 ? heads : kv_heads;
        // Estimate a full F16 cache per layer. Hybrid/recurrent families use manual placement.
        if (effective_heads <= 4096 && key <= 4096 && value <= 4096 &&
            key != 0 && value != 0 &&
            (arch == "llama" || arch == "qwen2" || arch == "qwen2moe" ||
             arch == "qwen3" || arch == "qwen3moe" || arch == "gemma" ||
             arch == "gemma2" || arch == "gemma3")) {
            info[2] = 2 * effective_heads * (key + value);
        }

        for (int64_t i = 0; i < gguf_get_n_tensors(model); ++i) {
            const auto * name = gguf_get_tensor_name(model, i);
            if (std::strncmp(name, "blk.", 4) != 0) continue;
            char * end = nullptr;
            const auto index = std::strtol(name + 4, &end, 10);
            if (end != name + 4 && *end == '.' && index >= 0 && uint64_t(index) < layers) {
                layer_bytes[index] += gguf_get_tensor_size(model, i);
            }
        }
        return int(layers);
    } catch (...) {
        return -1;
    }
}

EXPORT void orchard_cancel(bool value) {
    cancelled = value;
}

EXPORT int orchard_worker(int port, const char * token, const char * cache, int threads) {
    try {
        auto device = local_device();
        return device ? mesh_serve_rpc(port, token, cache, device, threads) : 3;
    } catch (...) {
        return 4;
    }
}

static void report_text(report_fn report, int kind, const std::string & text) {
    report(kind, text.data(), int(text.size()));
}

class bridges {
public:
    std::vector<std::string> endpoints;

    ~bridges() {
        for (const auto & endpoint : endpoints) {
            mesh_set_bridge_token(endpoint, nullptr);
        }
    }
};

static std::string render_prompt(llama_model * model, const char * prompt) {
    const char * chat_template = llama_model_chat_template(model, nullptr);
    if (!chat_template) {
        return prompt;
    }
    const llama_chat_message message{"user", prompt};
    std::vector<char> buffer(std::strlen(prompt) + 512);
    auto size = llama_chat_apply_template(chat_template, &message, 1, true, buffer.data(), buffer.size());
    if (size > int(buffer.size())) {
        buffer.resize(size);
        size = llama_chat_apply_template(chat_template, &message, 1, true, buffer.data(), buffer.size());
    }
    if (size < 0) {
        char architecture[16]{};
        llama_model_meta_val_str(model, "general.architecture", architecture, sizeof(architecture));
        if (std::strcmp(architecture, "gemma4") == 0 &&
            std::strstr(chat_template, "<|turn>") &&
            std::strstr(chat_template, "<turn|>")) {
            // Match the embedded single-message template. Tokenization adds the BOS.
            std::string rendered = std::string("<|turn>user\n") + prompt + "<turn|>\n<|turn>model\n";
            if (std::strstr(chat_template, "<|channel>thought\\n<channel|>")) {
                rendered += "<|channel>thought\n<channel|>";
            }
            return rendered;
        }
        throw std::runtime_error("This GGUF uses an unsupported chat template. Enable Raw prompt to provide its input format.");
    }
    return {buffer.data(), size_t(size)};
}

EXPORT int orchard_generate(const char * path, const char * prompt, const int * ports,
                           const char * const * keys, const float * weights, int workers, int context,
                           int limit, int threads, bool raw, report_fn report) {
    try {
        bridges active;
        std::vector<std::shared_ptr<void>> connections;
        auto params = llama_model_default_params();
        std::vector<ggml_backend_dev_t> devices;
        std::vector<float> split(llama_max_devices(), 0.0f);
        auto local = local_device();
        if (!local || workers < 0 || size_t(workers + 1) > split.size()) {
            throw std::runtime_error("Compute device unavailable or too many workers.");
        }
        for (int i = 0; i < workers; ++i) {
            if (cancelled) {
                return 2;
            }
            auto endpoint = "127.0.0.1:" + std::to_string(ports[i]);
            active.endpoints.push_back(endpoint);
            mesh_set_bridge_token(endpoint, keys[i]);
            auto connection = mesh_pin_bridge(endpoint);
            if (!connection) {
                throw std::runtime_error("Could not connect to worker " + std::to_string(i + 1) + ".");
            }
            connections.push_back(std::move(connection));
            auto registry = ggml_backend_rpc_add_server(endpoint.c_str());
            if (!registry || ggml_backend_reg_dev_count(registry) != 1) {
                throw std::runtime_error("Could not initialize worker " + std::to_string(i + 1) + ".");
            }
            devices.push_back(ggml_backend_reg_dev_get(registry, 0));
            split[i] = weights[i];
        }
        devices.push_back(local);
        devices.push_back(nullptr);
        split[workers] = weights[workers];
        params.devices = devices.data();
        params.split_mode = LLAMA_SPLIT_MODE_LAYER;
        params.n_gpu_layers = workers != 0 || ggml_backend_dev_type(local) != GGML_BACKEND_DEVICE_TYPE_CPU ? -1 : 0;
        params.tensor_split = split.data();
        struct load_progress {
            report_fn report;
            int last = -1;
        } progress{report};
        params.progress_callback_user_data = &progress;
        params.progress_callback = [](float fraction, void * data) {
            auto & progress = *static_cast<load_progress *>(data);
            const auto percent = int(std::clamp(fraction, 0.0f, 1.0f) * 100);
            if (percent != progress.last && (percent % 5 == 0 || percent > progress.last + 5)) {
                progress.last = percent;
                report_text(progress.report, 1, "Loading model weights · " + std::to_string(percent) + "%");
            }
            return !cancelled.load();
        };
        const llama_model_tensor_buft_override output_override[] = {
            {"^(output|output_norm)\\.", ggml_backend_dev_buffer_type(local)}, {nullptr, nullptr},
        };
        if (workers > 0) {
            params.tensor_buft_overrides = output_override;
        }

        report_text(report, 1, "Loading model weights");
        std::unique_ptr<llama_model, decltype(&llama_model_free)> model(
            llama_model_load_from_file(path, params), llama_model_free);
        if (cancelled) {
            return 2;
        }
        if (!model) {
            throw std::runtime_error("Model loading failed. Check the GGUF, split and available memory.");
        }
        auto input = raw ? std::string(prompt) : render_prompt(model.get(), prompt);
        const auto * vocab = llama_model_get_vocab(model.get());
        int count = llama_tokenize(vocab, input.data(), input.size(), nullptr, 0, true, true);
        if (count >= 0 || -count + limit > context) {
            throw std::runtime_error("The prompt and requested output exceed the selected context.");
        }
        std::vector<llama_token> tokens(-count);
        if (llama_tokenize(vocab, input.data(), input.size(), tokens.data(), tokens.size(), true, true) != -count) {
            throw std::runtime_error("Tokenization failed.");
        }

        auto config = llama_context_default_params();
        config.n_ctx = context;
        config.n_batch = std::min(256, context);
        config.n_ubatch = config.n_batch;
        config.n_threads = config.n_threads_batch = threads;
        config.abort_callback = [](void *) { return cancelled.load(); };
        std::unique_ptr<llama_context, decltype(&llama_free)> ctx(
            llama_init_from_model(model.get(), config), llama_free);
        if (!ctx) {
            throw std::runtime_error("Context allocation failed. Try a smaller context or change the model split.");
        }
        if (tokens.size() + limit > llama_n_ctx(ctx.get())) {
            throw std::runtime_error("The prompt and output exceed the model context.");
        }
        std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
            llama_sampler_chain_init(llama_sampler_chain_default_params()), llama_sampler_free);
        llama_sampler_chain_add(sampler.get(), llama_sampler_init_top_k(40));
        llama_sampler_chain_add(sampler.get(), llama_sampler_init_top_p(0.9f, 1));
        llama_sampler_chain_add(sampler.get(), llama_sampler_init_temp(0.7f));
        llama_sampler_chain_add(sampler.get(), llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

        report_text(report, 1, "Processing prompt");
        for (size_t start = 0; start < tokens.size() && !cancelled; start += config.n_batch) {
            int length = std::min<size_t>(config.n_batch, tokens.size() - start);
            if (llama_decode(ctx.get(), llama_batch_get_one(tokens.data() + start, length)) != 0 && !cancelled) {
                throw std::runtime_error("Prompt evaluation failed.");
            }
        }
        for (int i = 0; i < limit && !cancelled; i++) {
            auto token = llama_sampler_sample(sampler.get(), ctx.get(), -1);
            if (llama_vocab_is_eog(vocab, token)) {
                break;
            }
            char small[256];
            int size = llama_token_to_piece(vocab, token, small, sizeof(small), 0, false);
            if (size < 0) {
                std::vector<char> large(-size);
                size = llama_token_to_piece(vocab, token, large.data(), large.size(), 0, false);
                report(0, large.data(), std::max(0, size));
            } else {
                report(0, small, size);
            }
            if (i + 1 < limit && !cancelled &&
                llama_decode(ctx.get(), llama_batch_get_one(&token, 1)) != 0 && !cancelled) {
                throw std::runtime_error("Generation failed.");
            }
        }
        return cancelled ? 2 : 0;
    } catch (const std::exception & error) {
        report_text(report, 2, error.what());
        return 1;
    } catch (...) {
        report_text(report, 2, "The native runtime failed.");
        return 1;
    }
}
