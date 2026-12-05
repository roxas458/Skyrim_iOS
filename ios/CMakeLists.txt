cmake_minimum_required(VERSION 3.22)
project(SkyrimIOS VERSION 0.7.0 LANGUAGES C CXX OBJC)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
  message(FATAL_ERROR "Configure with -DCMAKE_SYSTEM_NAME=iOS and an iOS SDK")
endif()
set(RUNTIME "${CMAKE_CURRENT_SOURCE_DIR}/../runtime")
set(SDL_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../android/app/jni/SDL2")
set(SDL_SHARED OFF CACHE BOOL "" FORCE)
set(SDL_STATIC ON CACHE BOOL "" FORCE)
set(SDL_TEST OFF CACHE BOOL "" FORCE)
set(SDL_TESTS OFF CACHE BOOL "" FORCE)
option(SKYRIM_IOS_GAME "Build private experimental game target" OFF)
option(IOS_AUTHORIZED_GAME_INPUTS "Confirm rights to use all local game and runtime inputs" OFF)
add_subdirectory("${SDL_ROOT}" "${CMAKE_CURRENT_BINARY_DIR}/sdl" EXCLUDE_FROM_ALL)
add_executable(SkyrimIOS MACOSX_BUNDLE src/main.m src/runtime_probe.c
  src/runtime_validation.c src/vulkan_probe.m src/game_data.m
  src/audio_session.m src/audio_state.c src/audio_pcm.c src/touch_lab.m "${RUNTIME}/ios_touch.c" "${RUNTIME}/heap.c" "${RUNTIME}/fpu.c")
target_include_directories(SkyrimIOS PRIVATE "${RUNTIME}")
target_compile_definitions(SkyrimIOS PRIVATE SKYRIM_IOS GAME_SKYRIM LB_STRICT_ORDER)
# Compile-only migration gate, not linked to the diagnostic UIApplication.
add_library(ios_runtime_compilecheck OBJECT
  "${RUNTIME}/main.c" "${RUNTIME}/kernel32.c"
  "${RUNTIME}/dispatch.c" "${RUNTIME}/prof.c" "${RUNTIME}/ios_paths.c")
target_compile_definitions(ios_runtime_compilecheck PRIVATE SKYRIM_IOS GAME_SKYRIM LB_STRICT_ORDER)
target_include_directories(ios_runtime_compilecheck PRIVATE "${RUNTIME}")
set_target_properties(ios_runtime_compilecheck PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
add_dependencies(SkyrimIOS ios_runtime_compilecheck)
add_library(ios_audio_compilecheck OBJECT "${RUNTIME}/xaudio2.c" "${RUNTIME}/dsound.c")
target_compile_definitions(ios_audio_compilecheck PRIVATE SKYRIM_IOS GAME_SKYRIM)
target_include_directories(ios_audio_compilecheck PRIVATE "${RUNTIME}" "${SDL_ROOT}/../sdlinc")
target_link_libraries(ios_audio_compilecheck PRIVATE SDL2::SDL2-static)
set_target_properties(ios_audio_compilecheck PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
add_dependencies(SkyrimIOS ios_audio_compilecheck)
add_library(ios_input_compilecheck OBJECT "${RUNTIME}/input.c" "${RUNTIME}/platform_sdl.c")
target_compile_definitions(ios_input_compilecheck PRIVATE SKYRIM_IOS GAME_SKYRIM)
target_include_directories(ios_input_compilecheck PRIVATE "${RUNTIME}" "${SDL_ROOT}/../sdlinc")
target_link_libraries(ios_input_compilecheck PRIVATE SDL2::SDL2-static)
set_target_properties(ios_input_compilecheck PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
add_dependencies(SkyrimIOS ios_input_compilecheck)
target_link_libraries(SkyrimIOS PRIVATE SDL2::SDL2-static)
set_target_properties(SkyrimIOS PROPERTIES
  C_STANDARD 11
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "org.skyrimport.ios"
  XCODE_ATTRIBUTE_MARKETING_VERSION "${PROJECT_VERSION}"
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 7)
find_library(UIKIT UIKit REQUIRED)
find_library(FOUNDATION Foundation REQUIRED)
find_library(METAL Metal REQUIRED)
find_library(METALKIT MetalKit REQUIRED)
find_library(QUARTZCORE QuartzCore REQUIRED)
find_library(UTI UniformTypeIdentifiers REQUIRED)
find_library(AVFOUNDATION AVFoundation REQUIRED)
find_library(GAMECONTROLLER GameController REQUIRED)
target_link_libraries(SkyrimIOS PRIVATE ${UIKIT} ${FOUNDATION} ${METAL} ${METALKIT} ${QUARTZCORE} ${UTI} ${AVFOUNDATION} ${GAMECONTROLLER})
target_compile_options(SkyrimIOS PRIVATE -Wall -Wextra)

option(IOS_ENABLE_MOLTENVK "Link static MoltenVK for Vulkan diagnostics" OFF)
set(MOLTENVK_LIBRARY "" CACHE FILEPATH "Selected static MoltenVK binary")
set(MOLTENVK_INCLUDE "" CACHE PATH "MoltenVK package include directory")
if(IOS_ENABLE_MOLTENVK)
  if(NOT EXISTS "${MOLTENVK_LIBRARY}" OR NOT EXISTS "${MOLTENVK_INCLUDE}/vulkan/vulkan.h")
    message(FATAL_ERROR "Static MoltenVK slice and matching headers required")
  endif()
  target_compile_definitions(SkyrimIOS PRIVATE SKYRIM_MOLTENVK=1)
  target_include_directories(SkyrimIOS PRIVATE "${MOLTENVK_INCLUDE}")
  foreach(framework QuartzCore CoreGraphics IOSurface)
    find_library(IOS_${framework} ${framework} REQUIRED)
    target_link_libraries(SkyrimIOS PRIVATE "${IOS_${framework}}")
  endforeach()
  target_link_libraries(SkyrimIOS PRIVATE "${MOLTENVK_LIBRARY}" c++)
endif()

if(SKYRIM_IOS_GAME)
  include(cmake/GameTarget.cmake)
  # This build directory is game-only: the modified SDL static Vulkan loader
  # needs the game boot symbol, which the diagnostic application does not own.
  set_target_properties(SkyrimIOS PROPERTIES EXCLUDE_FROM_ALL TRUE)
endif()
