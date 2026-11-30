cmake_minimum_required(VERSION 3.24)
project(orchard_mesh LANGUAGES C CXX)

set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_BLAS OFF CACHE BOOL "" FORCE)
set(GGML_RPC ON CACHE BOOL "" FORCE)
set(GGML_RPC_RDMA OFF CACHE BOOL "" FORCE)
set(GGML_METAL_EMBED_LIBRARY ON CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_MTMD OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
set(LLAMA_OPENSSL OFF CACHE BOOL "" FORCE)
if(CMAKE_SYSTEM_NAME STREQUAL "iOS" AND CMAKE_OSX_SYSROOT MATCHES "simulator")
    set(GGML_METAL OFF CACHE BOOL "" FORCE)
endif()

include(FetchContent)
FetchContent_Declare(llama_cpp
    URL "${CMAKE_CURRENT_SOURCE_DIR}/llama-source.tar.gz"
    URL_HASH SHA256=77bbb6457c047764389c9cb4cca11329ca5a817bb375802b41f8967bb33620a2
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_MakeAvailable(llama_cpp)
# Generate the embedded RPC translation unit from the pinned upstream source.
set(RPC_DIR "${llama_cpp_SOURCE_DIR}/ggml/src/ggml-rpc")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${RPC_DIR}/ggml-rpc.cpp" "${CMAKE_CURRENT_SOURCE_DIR}/mesh_rpc.inc")
file(READ "${RPC_DIR}/ggml-rpc.cpp" RPC_SOURCE)
set(HELLO_LINE "    if (!negotiate_hello(sock, flags)) {")
string(FIND "${RPC_SOURCE}" "${HELLO_LINE}" HELLO_INDEX)
if(HELLO_INDEX EQUAL -1)
    message(FATAL_ERROR "The pinned RPC handshake changed")
endif()
string(REPLACE "${HELLO_LINE}"
    "    if (!mesh_authenticate_bridge(endpoint, sock)) { return false; }
${HELLO_LINE}"
    RPC_SOURCE "${RPC_SOURCE}")
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/mesh_rpc.inc" RPC_EXTENSION)
set(RPC_CONTENT "#include \"transport.h\"
#include <string>
static bool mesh_authenticate_bridge(const std::string &, const socket_ptr &);
${RPC_SOURCE}
${RPC_EXTENSION}")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/mesh_rpc.cpp"
    CONTENT "${RPC_CONTENT}" @ONLY)
set_source_files_properties("${RPC_DIR}/ggml-rpc.cpp"
    TARGET_DIRECTORY ggml-rpc PROPERTIES HEADER_FILE_ONLY TRUE)
target_sources(ggml-rpc PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/mesh_rpc.cpp")
target_include_directories(ggml-rpc PRIVATE "${RPC_DIR}")

add_library(orchard_runtime SHARED runtime.cpp)
target_compile_features(orchard_runtime PRIVATE cxx_std_17)
target_link_libraries(orchard_runtime PRIVATE llama ggml-rpc)
if(ANDROID)
    target_link_options(orchard_runtime PRIVATE "-Wl,-z,max-page-size=16384")
endif()
