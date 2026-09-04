cmake_minimum_required(VERSION 3.22.1)
project(ridetalk_opus LANGUAGES C CXX)

set(OPUS_BUILD_SHARED_LIBRARY OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)

if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/third_party/opus/CMakeLists.txt")
    message(FATAL_ERROR "libopus source missing. Run scripts/fetch-opus.ps1 or the GitHub Actions build.")
endif()

add_subdirectory(third_party/opus EXCLUDE_FROM_ALL)

add_library(ridetalk_opus SHARED opus_jni.cpp)
target_include_directories(ridetalk_opus PRIVATE third_party/opus/include)
target_link_libraries(ridetalk_opus PRIVATE opus log)
