// Compiled into llama.cpp's pinned ggml-rpc translation unit.
static std::mutex mesh_bridge_mutex;
static std::unordered_map<std::string, std::string> mesh_bridge_tokens;

void mesh_set_bridge_token(const std::string & endpoint, const char * token) {
    std::lock_guard<std::mutex> lock(mesh_bridge_mutex);
    if (token) {
        mesh_bridge_tokens[endpoint] = token;
    } else {
        mesh_bridge_tokens.erase(endpoint);
    }
}

static bool mesh_authenticate_bridge(const std::string & endpoint, const socket_ptr & sock) {
    std::lock_guard<std::mutex> lock(mesh_bridge_mutex);
    const auto token = mesh_bridge_tokens.find(endpoint);
    if (token == mesh_bridge_tokens.end()) {
        return false;
    }
    return sock->send_data(token->second.data(), token->second.size());
}

int mesh_serve_rpc(int port, const char * token, const char * cache, ggml_backend_dev_t device, int threads) {
    if (!rpc_transport_init()) {
        return 1;
    }
    auto socket = socket_t::connect("127.0.0.1", port);
    if (!socket || !socket->send_data(token, std::strlen(token))) {
        return 2;
    }

    std::unique_ptr<ggml_backend, decltype(&ggml_backend_free)> backend(
        ggml_backend_dev_init(device, nullptr), ggml_backend_free);
    if (!backend) {
        return 3;
    }
    auto registry = ggml_backend_dev_backend_reg(device);
    if (registry) {
        auto set_threads = reinterpret_cast<ggml_backend_set_n_threads_t>(
            ggml_backend_reg_get_proc_address(registry, "ggml_backend_set_n_threads"));
        if (set_threads) {
            set_threads(backend.get(), threads);
        }
    }
    rpc_serve_client({backend.get()}, cache, std::move(socket));
    return 0;
}

std::shared_ptr<void> mesh_pin_bridge(const std::string & endpoint) {
    return get_dispatcher(endpoint);
}
