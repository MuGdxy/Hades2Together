cmake_minimum_required(VERSION 3.20)
project(h2t_live_pause_hooks LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(h2t_live_pause_hooks SHARED
    live_pause_probe_dll.cpp
)

target_include_directories(h2t_live_pause_hooks PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}"
)

if(MSVC)
    target_compile_options(h2t_live_pause_hooks PRIVATE /W4 /WX /utf-8 /EHsc)
endif()

option(H2T_LIVE_PAUSE_BUILD_TESTS "Build C++ unit tests for h2t_live_pause_hooks" ON)
if(H2T_LIVE_PAUSE_BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/native_live_pause_hooks.cpp")
    add_executable(native_live_pause_hooks_test
        "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/native_live_pause_hooks.cpp"
    )
    target_include_directories(native_live_pause_hooks_test PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}"
    )
    if(MSVC)
        target_compile_options(native_live_pause_hooks_test PRIVATE /W4 /WX /utf-8 /EHsc)
    endif()
endif()
