# llama.cpp source snapshot

`llama-source.tar.gz` contains the build inputs from llama.cpp commit `9a278b02b83d476d7c9758c8c91e32392f896e66`. The archive lets the native build run without fetching models or the upstream repository. CMake checks its SHA-256 before extraction. [Upstream commit](https://github.com/ggml-org/llama.cpp/tree/9a278b02b83d476d7c9758c8c91e32392f896e66)

To reproduce it from a checkout at that commit, use Git's archive command.

```sh
git archive --format=tar.gz --prefix=llama.cpp/ --output=/absolute/path/llama-source.tar.gz HEAD CMakeLists.txt LICENSE AUTHORS cmake ggml include src vendor licenses
```

The build generates its RPC translation unit from the archived original. `mesh_rpc.inc` adds an authenticated loopback bridge and an embedded worker entry point. See `LLAMA-LICENSE` for the upstream MIT license.
