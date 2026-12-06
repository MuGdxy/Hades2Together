cmake_minimum_required(VERSION 3.20)
project(h2t_steam_bridge LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(h2t_steam_bridge SHARED
    steam_bridge_dll.cpp
)

target_include_directories(h2t_steam_bridge PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}"
)

if(MSVC)
    target_compile_options(h2t_steam_bridge PRIVATE /W4 /WX /utf-8 /EHsc)
endif()

option(H2T_STEAM_BRIDGE_BUILD_TESTS "Build C++ unit tests for h2t_steam_bridge" ON)
if(H2T_STEAM_BRIDGE_BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/native_steam_bridge.cpp")
    add_executable(native_steam_bridge_test
        "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/native_steam_bridge.cpp"
    )
    target_include_directories(native_steam_bridge_test PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}"
    )
    if(MSVC)
        target_compile_options(native_steam_bridge_test PRIVATE /W4 /WX /utf-8 /EHsc)
    endif()
endif()

if(H2T_STEAM_BRIDGE_BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/steam_bridge_lanes_test.cpp")
    add_executable(steam_bridge_lanes_test
        "${CMAKE_CURRENT_SOURCE_DIR}/../../tests/steam_bridge_lanes_test.cpp"
    )
    target_include_directories(steam_bridge_lanes_test PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}"
    )
    if(MSVC)
        target_compile_options(steam_bridge_lanes_test PRIVATE /W4 /WX /utf-8 /EHsc)
    endif()
endif()
