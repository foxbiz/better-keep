cmake_minimum_required(VERSION 3.22)
project(better_keep_whisper LANGUAGES C CXX)

# Keep the package's targets, flags and bundled whisper.cpp. Patch only the
# generated build copy of the 1.0.1 request bridge, never the shared pub cache.
set(bridge "${WHISPER_SRC_DIR}/main.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${bridge}")
file(READ "${bridge}" source)
set(init "struct whisper_context *ctx = whisper_init_from_file(params.model.c_str());")
string(REPLACE "${init}" "${init}
    if (!ctx) {
        return {{\"@type\", \"error\"}, {\"message\", \"failed to load model\"}};
    }" guarded "${source}")
if(guarded STREQUAL source)
    message(FATAL_ERROR "Whisper bridge changed. Review the model-load guard before upgrading.")
endif()
file(CONFIGURE OUTPUT guarded.cpp CONTENT "${guarded}" @ONLY)
if(ANDROID)
    add_subdirectory("${WHISPER_SRC_DIR}" upstream)
    set_property(TARGET whisper_flutter PROPERTY SOURCES "${CMAKE_CURRENT_BINARY_DIR}/guarded.cpp")
    target_include_directories(whisper_flutter PRIVATE "${WHISPER_SRC_DIR}")
else()
    # Exercise the same bridge on the host without Android-specific linker flags.
    enable_testing()
    add_executable(guard_test guard_test.cpp guarded.cpp
        "${WHISPER_SRC_DIR}/whisper.cpp/ggml.c"
        "${WHISPER_SRC_DIR}/whisper.cpp/whisper.cpp")
    target_compile_features(guard_test PRIVATE cxx_std_20)
    target_include_directories(guard_test PRIVATE "${WHISPER_SRC_DIR}")
    add_test(NAME invalid_model COMMAND guard_test)
endif()
