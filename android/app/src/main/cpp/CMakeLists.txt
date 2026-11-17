cmake_minimum_required(VERSION 3.18)
project(venera-acnet)

set(CMAKE_CXX_STANDARD 17)

# ncnn Android Vulkan SDK. Ported from mihon-webdav (Apache-2.0): the SDK ships
# libncnn.a plus glslang, and glslc from the NDK compiles the fused shaders.
set(NCNN_SDK_DIR "${NCNN_SDK_DIR}" CACHE PATH "Path to the ncnn Android Vulkan SDK")

if(NOT NCNN_SDK_DIR AND DEFINED ENV{NCNN_SDK_DIR})
    set(NCNN_SDK_DIR "$ENV{NCNN_SDK_DIR}")
endif()

if(NOT NCNN_SDK_DIR)
    message(FATAL_ERROR
        "NCNN_SDK_DIR is not set. Download ncnn-<date>-android-vulkan and point "
        "ncnn.sdk.dir in android/local.properties (or the NCNN_SDK_DIR "
        "environment variable) at its root.")
endif()

set(ncnn_DIR ${NCNN_SDK_DIR}/${ANDROID_ABI}/lib/cmake/ncnn)

if(NOT EXISTS "${ncnn_DIR}/ncnnConfig.cmake" AND NOT EXISTS "${ncnn_DIR}/ncnn-config.cmake")
    message(FATAL_ERROR
        "Could not find the ncnn CMake package for ABI ${ANDROID_ABI} under "
        "${ncnn_DIR}. Check that NCNN_SDK_DIR points at the SDK root.")
endif()

find_package(ncnn REQUIRED)

file(GLOB GLSLC_CANDIDATES
    "${ANDROID_NDK}/shader-tools/*/glslc"
    "${ANDROID_NDK}/shader-tools/*/glslc.exe"
)
if(GLSLC_CANDIDATES)
    list(GET GLSLC_CANDIDATES 0 GLSLC_EXECUTABLE)
else()
    find_program(GLSLC_EXECUTABLE glslc REQUIRED)
endif()

set(GENERATED_SHADER_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated-shaders")
file(MAKE_DIRECTORY "${GENERATED_SHADER_DIR}")

set(FUSED_PREPROC_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_fused_preproc.comp")
set(FUSED_POSTPROC_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_fused_postproc.comp")
# luma variants: Anime4K ACNet is a single-channel (brightness) model, the
# 3-channel fused shaders do not apply to it.
set(FUSED_PREPROC_LUMA_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_fused_preproc_luma.comp")
set(FUSED_POSTPROC_LUMA_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_fused_postproc_luma.comp")
# C2: readout probe that writes into an AHardwareBuffer-backed image.
set(AHB_PROBE_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_ahb_probe.comp")
# C2: GPU buffer -> AHardwareBuffer copy used for zero-copy page textures.
set(AHB_COPY_SHADER "${CMAKE_CURRENT_SOURCE_DIR}/waifu2x_ahb_copy.comp")

set(FUSED_SHADER_OUTPUTS
    "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_fp16.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_fp16.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_fp32.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_fp32.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_luma_fp16.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_luma_fp16.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_luma_fp32.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_luma_fp32.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_ahb_probe.inc"
    "${GENERATED_SHADER_DIR}/waifu2x_ahb_copy.inc"
)

add_custom_command(
    OUTPUT ${FUSED_SHADER_OUTPUTS}
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -DFUSED_FP16=1 -mfmt=c "${FUSED_PREPROC_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_fp16.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -DFUSED_FP16=1 -mfmt=c "${FUSED_POSTPROC_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_fp16.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${FUSED_PREPROC_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_fp32.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${FUSED_POSTPROC_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_fp32.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -DFUSED_FP16=1 -mfmt=c "${FUSED_PREPROC_LUMA_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_luma_fp16.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -DFUSED_FP16=1 -mfmt=c "${FUSED_POSTPROC_LUMA_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_luma_fp16.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${FUSED_PREPROC_LUMA_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_preproc_luma_fp32.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${FUSED_POSTPROC_LUMA_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_fused_postproc_luma_fp32.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${AHB_PROBE_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_ahb_probe.inc"
    COMMAND "${GLSLC_EXECUTABLE}" -g -fshader-stage=compute --target-env=vulkan1.0 -mfmt=c "${AHB_COPY_SHADER}" -o "${GENERATED_SHADER_DIR}/waifu2x_ahb_copy.inc"
    DEPENDS "${FUSED_PREPROC_SHADER}" "${FUSED_POSTPROC_SHADER}" "${AHB_PROBE_SHADER}" "${AHB_COPY_SHADER}"
            "${FUSED_PREPROC_LUMA_SHADER}" "${FUSED_POSTPROC_LUMA_SHADER}"
    VERBATIM
)
add_custom_target(venera-acnet-shaders DEPENDS ${FUSED_SHADER_OUTPUTS})

add_library(venera_acnet SHARED
    waifu2x.cpp
    acnet_ffi.cpp
    flutter_texture.cpp
    ahb_vulkan_probe.cpp
)
add_dependencies(venera_acnet venera-acnet-shaders)

# AGP passes -DCMAKE_BUILD_TYPE=Debug for debug variants which drops to -O0;
# the pixel pre/post processing loops get an order of magnitude slower.
target_compile_options(venera_acnet PRIVATE
    $<$<CONFIG:Debug>:-O2>
    -fno-math-errno
)

target_include_directories(venera_acnet PRIVATE
    ${CMAKE_SOURCE_DIR}
    ${GENERATED_SHADER_DIR}
)

target_link_libraries(venera_acnet
    ncnn
    android
    log
    vulkan
    GLESv3
    EGL
    dl
)
