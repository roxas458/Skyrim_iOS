cmake_minimum_required(VERSION 3.22)
project(SkyrimIOS VERSION 0.2.0 LANGUAGES C OBJC)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
  message(FATAL_ERROR "Configure with -DCMAKE_SYSTEM_NAME=iOS and an iOS SDK")
endif()
set(RUNTIME "${CMAKE_CURRENT_SOURCE_DIR}/../runtime")
add_executable(SkyrimIOS MACOSX_BUNDLE src/main.m src/runtime_probe.c
  src/runtime_validation.c "${RUNTIME}/heap.c" "${RUNTIME}/fpu.c")
target_include_directories(SkyrimIOS PRIVATE "${RUNTIME}")
target_compile_definitions(SkyrimIOS PRIVATE SKYRIM_IOS GAME_SKYRIM LB_STRICT_ORDER)
# Compile-only migration gate, not linked to the diagnostic UIApplication.
add_library(ios_runtime_compilecheck OBJECT
  "${RUNTIME}/main.c" "${RUNTIME}/kernel32.c"
  "${RUNTIME}/dispatch.c" "${RUNTIME}/prof.c")
target_compile_definitions(ios_runtime_compilecheck PRIVATE SKYRIM_IOS GAME_SKYRIM LB_STRICT_ORDER)
target_include_directories(ios_runtime_compilecheck PRIVATE "${RUNTIME}")
set_target_properties(ios_runtime_compilecheck PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
add_dependencies(SkyrimIOS ios_runtime_compilecheck)
set_target_properties(SkyrimIOS PROPERTIES
  C_STANDARD 11
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "org.skyrimport.ios"
  XCODE_ATTRIBUTE_MARKETING_VERSION "${PROJECT_VERSION}"
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 2)
find_library(UIKIT UIKit REQUIRED)
find_library(FOUNDATION Foundation REQUIRED)
find_library(METAL Metal REQUIRED)
find_library(METALKIT MetalKit REQUIRED)
target_link_libraries(SkyrimIOS PRIVATE ${UIKIT} ${FOUNDATION} ${METAL} ${METALKIT})
target_compile_options(SkyrimIOS PRIVATE -Wall -Wextra)
